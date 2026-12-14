//! Native Zero-Crate Hiccup -> HTML Renderer (`ec.html/render`, `ec.html/escape`).
//!
//! Byte-exact semantic mirror of `packages/ec/lib/live/hiccup.ec`, writing directly into a
//! single pre-allocated UTF-8 `String` buffer with zero intermediate string/list
//! allocations per node.

use crate::host_ec::json_encode;
use crate::macro_eval::EvalRuntime;
use crate::value::{atom_name, intern_atom, AtomId, HeapPayload, Value};
use std::cell::RefCell;
use std::sync::OnceLock;

struct HtmlAtoms {
    id: AtomId,
    class: AtomId,
    key: AtomId,
    live_region: AtomId,
    live_memo: AtomId,
}

#[inline]
fn html_atoms() -> &'static HtmlAtoms {
    static ATOMS: OnceLock<HtmlAtoms> = OnceLock::new();
    ATOMS.get_or_init(|| HtmlAtoms {
        id: intern_atom("id"),
        class: intern_atom("class"),
        key: intern_atom("key"),
        live_region: intern_atom("live/region"),
        live_memo: intern_atom("live/memo"),
    })
}

thread_local! {
    static HTML_BUF: RefCell<String> = RefCell::new(String::with_capacity(16384));
}

#[inline]
fn escape_value_into(v: &Value, out: &mut String) {
    let mut scratch = [0u8; 5];
    if let Some(s) = v.as_str(&mut scratch) {
        escape_html_into(s, out);
    } else if let Some(n) = v.as_int() {
        let _ = write!(out, "{}", n);
    } else if !v.is_nil() {
        let s = format!("{}", v);
        escape_html_into(&s, out);
    }
}
use std::fmt::Write;

#[inline]
pub fn escape_html_into(s: &str, out: &mut String) {
    let bytes = s.as_bytes();
    let mut last = 0usize;
    for (i, &b) in bytes.iter().enumerate() {
        let rep = match b {
            b'&' => "&amp;",
            b'<' => "&lt;",
            b'>' => "&gt;",
            b'"' => "&quot;",
            b'\'' => "&#39;",
            _ => continue,
        };
        if i > last {
            out.push_str(&s[last..i]);
        }
        out.push_str(rep);
        last = i + 1;
    }
    if last < bytes.len() {
        out.push_str(&s[last..]);
    }
}

#[inline]
fn escape_sq_attr_into(s: &str, out: &mut String) {
    let bytes = s.as_bytes();
    let mut last = 0usize;
    for (i, &b) in bytes.iter().enumerate() {
        let rep = match b {
            b'&' => "&amp;",
            b'<' => "&lt;",
            b'>' => "&gt;",
            b'\'' => "&#39;",
            _ => continue,
        };
        if i > last {
            out.push_str(&s[last..i]);
        }
        out.push_str(rep);
        last = i + 1;
    }
    if last < bytes.len() {
        out.push_str(&s[last..]);
    }
}

pub fn escape_html(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    escape_html_into(s, &mut out);
    out
}

#[inline]
fn is_void_tag(tag: &str) -> bool {
    matches!(
        tag,
        "area"
            | "base"
            | "br"
            | "col"
            | "embed"
            | "hr"
            | "img"
            | "input"
            | "link"
            | "meta"
            | "param"
            | "source"
            | "track"
            | "wbr"
    )
}

#[inline]
fn is_raw_text_tag(tag: &str) -> bool {
    matches!(tag, "style" | "script")
}

#[inline]
fn is_table_section(tag: &str) -> bool {
    matches!(tag, "table" | "thead" | "tbody" | "tfoot")
}

#[inline]
fn kw_full_and_short(atom: AtomId) -> (String, String) {
    let full = atom_name(atom);
    if let Some((_, short)) = full.split_once('/') {
        let s = short.to_string();
        (full, s)
    } else {
        (full.clone(), full)
    }
}

#[inline]
fn key_short_name(k: &Value) -> String {
    if let Some(a) = k.as_atom() {
        let (_, short) = kw_full_and_short(a);
        short
    } else if let Some(s) = k.as_str_owned() {
        s
    } else if let Some(a) = k.as_symbol() {
        let (_, short) = kw_full_and_short(a);
        short
    } else {
        format!("{}", k)
    }
}

struct ParsedTag<'a> {
    tag: &'a str,
    id: Option<&'a str>,
    classes: Vec<&'a str>,
}

fn parse_tag_str(s: &str) -> ParsedTag<'_> {
    let bytes = s.as_bytes();
    let mut cut = bytes.len();
    for (i, &b) in bytes.iter().enumerate() {
        if b == b'#' || b == b'.' {
            cut = i;
            break;
        }
    }
    let tag = &s[..cut];
    if cut == bytes.len() {
        return ParsedTag {
            tag,
            id: None,
            classes: Vec::new(),
        };
    }
    let mut id: Option<&str> = None;
    let mut classes: Vec<&str> = Vec::new();
    let mut i = cut;
    while i < bytes.len() {
        let marker = bytes[i];
        let start = i + 1;
        let mut end = start;
        while end < bytes.len() && bytes[end] != b'#' && bytes[end] != b'.' {
            end += 1;
        }
        if end > start {
            if marker == b'#' {
                id = Some(&s[start..end]);
            } else if marker == b'.' {
                classes.push(&s[start..end]);
            }
        }
        i = end;
    }
    ParsedTag { tag, id, classes }
}

fn is_map_val(v: &Value) -> bool {
    matches!(
        v.as_heap().map(|h| &h.payload),
        Some(HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. })
    )
}

#[inline]
fn value_to_display(v: &Value) -> String {
    if let Some(s) = v.as_str_owned() {
        s
    } else if v.is_nil() {
        String::new()
    } else {
        format!("{}", v)
    }
}

fn render_attrs_into(parsed: &ParsedTag<'_>, attrs: Option<&Value>, out: &mut String) -> Result<(), String> {
    let mut explicit_id: Option<Value> = None;
    let mut explicit_class: Option<Value> = None;
    let entries: Vec<(Value, Value)> = if let Some(m) = attrs {
        m.map_entries()
    } else {
        Vec::new()
    };

    for (k, v) in &entries {
        if let Some(a) = k.as_atom() {
            let full = atom_name(a);
            if full == "id" {
                if !v.is_nil() && v.as_bool() != Some(false) {
                    explicit_id = Some(v.clone());
                }
            } else if full == "class" {
                if !v.is_nil() {
                    explicit_class = Some(v.clone());
                }
            }
        }
    }

    // 1. id attribute
    if let Some(id_val) = explicit_id {
        out.push_str(" id=\"");
        let s = value_to_display(&id_val);
        escape_html_into(&s, out);
        out.push('"');
    } else if let Some(sh_id) = parsed.id {
        out.push_str(" id=\"");
        escape_html_into(sh_id, out);
        out.push('"');
    }

    // 2. class attribute (shorthand classes + explicit :class)
    let has_sh_cls = !parsed.classes.is_empty();
    let exp_cls_str = explicit_class.as_ref().map(value_to_display);
    let has_exp_cls = exp_cls_str.as_deref().map(|s| !s.is_empty()).unwrap_or(false);
    if has_sh_cls || has_exp_cls {
        out.push_str(" class=\"");
        let mut first = true;
        for c in &parsed.classes {
            if !first {
                out.push(' ');
            }
            first = false;
            escape_html_into(c, out);
        }
        if let Some(ref ec) = exp_cls_str {
            if !first {
                out.push(' ');
            }
            escape_html_into(ec, out);
        }
        out.push('"');
    }

    // 3. remaining attributes
    for (k, v) in &entries {
        if let Some(a) = k.as_atom() {
            let full = atom_name(a);
            if full == "live/region" {
                let j = json_encode(v)?;
                out.push_str(" data-live-region='");
                escape_html_into(&j, out);
                out.push('\'');
                continue;
            }
            if full == "live/memo" {
                continue;
            }
        }
        let kn = key_short_name(k);
        if kn == "id" || kn == "class" {
            continue;
        }
        if kn == "key" {
            out.push_str(" data-key=\"");
            let s = value_to_display(v);
            escape_html_into(&s, out);
            out.push('"');
            continue;
        }
        if let Some(ev) = kn.strip_prefix("on-") {
            if v.is_nil() || v.as_bool() == Some(false) {
                continue;
            }
            let j = json_encode(v)?;
            out.push_str(" data-ev-");
            out.push_str(ev);
            out.push_str("='");
            escape_sq_attr_into(&j, out);
            out.push('\'');
            continue;
        }
        if let Some(b) = v.as_bool() {
            if b {
                out.push(' ');
                out.push_str(&kn);
            }
            continue;
        }
        if v.is_nil() {
            continue;
        }
        out.push(' ');
        out.push_str(&kn);
        out.push_str("=\"");
        escape_value_into(v, out);
        out.push('"');
    }
    Ok(())
}

fn child_elem_tag(v: &Value) -> Option<String> {
    if let Some(h) = v.as_heap() {
        if let HeapPayload::Vec(xs) = &h.payload {
            if let Some(first) = xs.first() {
                if let Some(a) = first.as_atom() {
                    let (_, short) = kw_full_and_short(a);
                    return Some(parse_tag_str(&short).tag.to_string());
                }
            }
        }
    }
    None
}

fn splice_children(rt: &mut EvalRuntime, items: &[Value], out: &mut Vec<Value>) -> Result<(), String> {
    for item in items {
        splice_one(rt, item, out)?;
    }
    Ok(())
}

fn splice_one(rt: &mut EvalRuntime, item: &Value, out: &mut Vec<Value>) -> Result<(), String> {
    if item.is_nil() || item.is_empty_list() {
        return Ok(());
    }
    if let Some(h) = item.as_heap() {
        match &h.payload {
            HeapPayload::Cons(head, tail) => {
                let h_val = head.clone();
                let t_val = tail.clone();
                splice_one(rt, &h_val, out)?;
                let mut cur = t_val;
                loop {
                    if cur.is_nil() || cur.is_empty_list() {
                        break;
                    }
                    let forced = rt.force_lazy(&cur)?;
                    if forced.is_nil() || forced.is_empty_list() {
                        break;
                    }
                    if let Some(ch) = forced.as_heap() {
                        if let HeapPayload::Cons(ch_h, ch_t) = &ch.payload {
                            let hv = ch_h.clone();
                            let tv = ch_t.clone();
                            splice_one(rt, &hv, out)?;
                            cur = tv;
                            continue;
                        }
                    }
                    splice_one(rt, &forced, out)?;
                    break;
                }
                return Ok(());
            }
            HeapPayload::LazySeq(_) => {
                let forced = rt.force_lazy(item)?;
                return splice_one(rt, &forced, out);
            }
            _ => {}
        }
    }
    out.push(item.clone());
    Ok(())
}

fn parser_fixup_children(section: &str, children: Vec<Value>) -> Vec<Value> {
    let in_table = section == "table";
    let needs_fix = children.iter().any(|c| {
        if let Some(t) = child_elem_tag(c) {
            t == "td" || t == "th" || (in_table && t == "tr")
        } else {
            false
        }
    });
    if !needs_fix {
        return children;
    }

    let mut out: Vec<Value> = Vec::with_capacity(children.len());
    let mut body: Vec<Value> = Vec::new();
    let mut row: Vec<Value> = Vec::new();

    let flush_row = |row: &mut Vec<Value>, body: &mut Vec<Value>, out: &mut Vec<Value>| {
        if !row.is_empty() {
            let mut tr_items = Vec::with_capacity(row.len() + 1);
            tr_items.push(Value::keyword("tr"));
            tr_items.append(row);
            let tr = Value::vec(tr_items);
            if in_table {
                body.push(tr);
            } else {
                out.push(tr);
            }
        }
    };
    let flush_body = |body: &mut Vec<Value>, out: &mut Vec<Value>| {
        if !body.is_empty() {
            let mut tb_items = Vec::with_capacity(body.len() + 1);
            tb_items.push(Value::keyword("tbody"));
            tb_items.append(body);
            out.push(Value::vec(tb_items));
        }
    };

    for c in children {
        let t = child_elem_tag(&c);
        match t.as_deref() {
            Some("td") | Some("th") => row.push(c),
            Some("tr") => {
                flush_row(&mut row, &mut body, &mut out);
                if in_table {
                    body.push(c);
                } else {
                    out.push(c);
                }
            }
            _ => {
                flush_row(&mut row, &mut body, &mut out);
                flush_body(&mut body, &mut out);
                out.push(c);
            }
        }
    }
    flush_row(&mut row, &mut body, &mut out);
    flush_body(&mut body, &mut out);
    out
}

fn render_raw_child(rt: &mut EvalRuntime, node: &Value, out: &mut String) -> Result<(), String> {
    if node.is_nil() || node.is_empty_list() {
        return Ok(());
    }
    let mut scratch = [0u8; 5];
    if let Some(s) = node.as_str(&mut scratch) {
        out.push_str(s);
        return Ok(());
    }
    if let Some(n) = node.as_int() {
        let _ = write!(out, "{}", n);
        return Ok(());
    }
    if let Some(h) = node.as_heap() {
        match &h.payload {
            HeapPayload::Cons(head, tail) => {
                let hv = head.clone();
                let tv = tail.clone();
                render_raw_child(rt, &hv, out)?;
                let mut cur = tv;
                loop {
                    if cur.is_nil() || cur.is_empty_list() {
                        break;
                    }
                    let forced = rt.force_lazy(&cur)?;
                    if forced.is_nil() || forced.is_empty_list() {
                        break;
                    }
                    if let Some(ch) = forced.as_heap() {
                        if let HeapPayload::Cons(ch_h, ch_t) = &ch.payload {
                            let h2 = ch_h.clone();
                            let t2 = ch_t.clone();
                            render_raw_child(rt, &h2, out)?;
                            cur = t2;
                            continue;
                        }
                    }
                    render_raw_child(rt, &forced, out)?;
                    break;
                }
                return Ok(());
            }
            HeapPayload::LazySeq(_) => {
                let forced = rt.force_lazy(node)?;
                return render_raw_child(rt, &forced, out);
            }
            _ => {}
        }
    }
    let s = format!("{}", node);
    out.push_str(&s);
    Ok(())
}

pub fn render_node_into(rt: &mut EvalRuntime, node: &Value, out: &mut String) -> Result<(), String> {
    if node.is_nil() || node.is_empty_list() {
        return Ok(());
    }
    let mut scratch = [0u8; 5];
    if let Some(s) = node.as_str(&mut scratch) {
        escape_html_into(s, out);
        return Ok(());
    }
    if let Some(n) = node.as_int() {
        let _ = write!(out, "{}", n);
        return Ok(());
    }
    if let Some(f) = node.as_float() {
        let _ = write!(out, "{}", f);
        return Ok(());
    }

    if let Some(h) = node.as_heap() {
        match &h.payload {
            HeapPayload::Vec(xs) => {
                if xs.is_empty() {
                    return Ok(());
                }
                let first = &xs[0];
                if let Some(tag_atom) = first.as_atom() {
                    // Element [:tag attrs? child*]
                    let (_, tag_short) = kw_full_and_short(tag_atom);
                    let parsed = parse_tag_str(&tag_short);
                    let has_attrs = xs.len() > 1 && is_map_val(&xs[1]);
                    let attrs = if has_attrs { Some(&xs[1]) } else { None };
                    let child_start = if has_attrs { 2 } else { 1 };

                    out.push('<');
                    out.push_str(parsed.tag);
                    render_attrs_into(&parsed, attrs, out)?;
                    out.push('>');

                    if is_void_tag(parsed.tag) {
                        return Ok(());
                    }

                    if is_raw_text_tag(parsed.tag) {
                        for c in &xs[child_start..] {
                            render_raw_child(rt, c, out)?;
                        }
                    } else if is_table_section(parsed.tag) {
                        let mut flat = Vec::with_capacity(xs.len() - child_start);
                        splice_children(rt, &xs[child_start..], &mut flat)?;
                        let fixed = parser_fixup_children(parsed.tag, flat);
                        for c in &fixed {
                            render_node_into(rt, c, out)?;
                        }
                    } else {
                        for c in &xs[child_start..] {
                            render_node_into(rt, c, out)?;
                        }
                    }

                    out.push_str("</");
                    out.push_str(parsed.tag);
                    out.push('>');
                    return Ok(());
                } else if is_map_val(first) {
                    return Err(format!(
                        "hiccup: a vector with attributes needs a tag [:tag {{…}} …], got {}",
                        node
                    ));
                } else {
                    // Vector group of children
                    for c in xs.iter() {
                        render_node_into(rt, c, out)?;
                    }
                    return Ok(());
                }
            }
            HeapPayload::Cons(head, tail) => {
                let hv = head.clone();
                let tv = tail.clone();
                render_node_into(rt, &hv, out)?;
                let mut cur = tv;
                loop {
                    if cur.is_nil() || cur.is_empty_list() {
                        break;
                    }
                    let forced = rt.force_lazy(&cur)?;
                    if forced.is_nil() || forced.is_empty_list() {
                        break;
                    }
                    if let Some(ch) = forced.as_heap() {
                        if let HeapPayload::Cons(ch_h, ch_t) = &ch.payload {
                            let h2 = ch_h.clone();
                            let t2 = ch_t.clone();
                            render_node_into(rt, &h2, out)?;
                            cur = t2;
                            continue;
                        }
                    }
                    render_node_into(rt, &forced, out)?;
                    break;
                }
                return Ok(());
            }
            HeapPayload::LazySeq(_) => {
                let forced = rt.force_lazy(node)?;
                return render_node_into(rt, &forced, out);
            }
            HeapPayload::Decimal(_) | HeapPayload::BigInt(_) | HeapPayload::Int64(_) => {
                let _ = write!(out, "{}", node);
                return Ok(());
            }
            _ => {}
        }
    }

    let s = format!("{}", node);
    escape_html_into(&s, out);
    Ok(())
}

pub fn render_hiccup(rt: &mut EvalRuntime, node: &Value) -> Result<String, String> {
    HTML_BUF.with(|cell| {
        let mut buf = cell.borrow_mut();
        buf.clear();
        render_node_into(rt, node, &mut buf)?;
        let out = buf.clone();
        if buf.capacity() > 512 * 1024 {
            buf.shrink_to(16384);
        }
        Ok(out)
    })
}

pub fn render_hiccup_value(rt: &mut EvalRuntime, node: &Value) -> Result<Value, String> {
    HTML_BUF.with(|cell| {
        let mut buf = cell.borrow_mut();
        buf.clear();
        render_node_into(rt, node, &mut buf)?;
        let val = Value::string(&buf);
        if buf.capacity() > 512 * 1024 {
            buf.shrink_to(16384);
        }
        Ok(val)
    })
}

/// Flatten children identically to `live.diff/splice-children`: drops nil/empty-list,
/// splices Cons/LazySeq and vector groups (non-keyword, non-map head).
fn splice_diff_one(rt: &mut EvalRuntime, item: &Value, out: &mut Vec<Value>) -> Result<(), String> {
    if item.is_nil() || item.is_empty_list() {
        return Ok(());
    }
    if let Some(h) = item.as_heap() {
        match &h.payload {
            HeapPayload::Vec(xs) => {
                if xs.is_empty() {
                    return Ok(());
                }
                let first = &xs[0];
                if first.as_atom().is_some() || is_map_val(first) {
                    out.push(item.clone());
                } else {
                    for c in xs.iter() {
                        splice_diff_one(rt, c, out)?;
                    }
                }
                return Ok(());
            }
            HeapPayload::Cons(head, tail) => {
                let hv = head.clone();
                let tv = tail.clone();
                splice_diff_one(rt, &hv, out)?;
                let mut cur = tv;
                loop {
                    if cur.is_nil() || cur.is_empty_list() {
                        break;
                    }
                    let forced = rt.force_lazy(&cur)?;
                    if forced.is_nil() || forced.is_empty_list() {
                        break;
                    }
                    if let Some(ch) = forced.as_heap() {
                        if let HeapPayload::Cons(ch_h, ch_t) = &ch.payload {
                            let h2 = ch_h.clone();
                            let t2 = ch_t.clone();
                            splice_diff_one(rt, &h2, out)?;
                            cur = t2;
                            continue;
                        }
                    }
                    splice_diff_one(rt, &forced, out)?;
                    break;
                }
                return Ok(());
            }
            HeapPayload::LazySeq(_) => {
                let forced = rt.force_lazy(item)?;
                return splice_diff_one(rt, &forced, out);
            }
            _ => {}
        }
    }
    out.push(item.clone());
    Ok(())
}

/// Native byte-exact mirror of `live.diff/normalize`:
/// folds tag shorthand (`:span.x#id` -> `:span` + merged `:class`/`:id`),
/// ensures explicit attrs map with `:key` and `:live/memo` stripped,
/// splices child groups/seqs/nils, and applies HTML table-section fixups.
pub fn normalize_hiccup(rt: &mut EvalRuntime, node: &Value) -> Result<Value, String> {
    let Some(h) = node.as_heap() else {
        return Ok(node.clone());
    };
    let HeapPayload::Vec(xs) = &h.payload else {
        return Ok(node.clone());
    };
    if xs.is_empty() {
        return Ok(node.clone());
    }
    let Some(tag_atom) = xs[0].as_atom() else {
        return Ok(node.clone());
    };

    let atoms = html_atoms();
    let (_, tag_short) = kw_full_and_short(tag_atom);
    let parsed = parse_tag_str(&tag_short);
    let has_shorthand = parsed.id.is_some() || !parsed.classes.is_empty();
    let bare_tag = if has_shorthand {
        Value::atom(intern_atom(parsed.tag))
    } else {
        xs[0].clone()
    };

    let has_attrs = xs.len() > 1 && is_map_val(&xs[1]);
    let child_start = if has_attrs { 2 } else { 1 };
    let mut attrs = if has_attrs {
        xs[1].clone()
    } else {
        Value::empty_map()
    };

    if has_shorthand {
        // Merge shorthand classes ahead of explicit :class
        let mut cls = String::new();
        for c in &parsed.classes {
            if !cls.is_empty() {
                cls.push(' ');
            }
            cls.push_str(c);
        }
        let exp_cls = attrs.map_get_atom(atoms.class);
        if !exp_cls.is_nil() {
            let mut sc = [0u8; 5];
            if !cls.is_empty() {
                cls.push(' ');
            }
            if let Some(s) = exp_cls.as_str(&mut sc) {
                cls.push_str(s);
            } else {
                let _ = write!(cls, "{}", exp_cls);
            }
        }
        let cls_key = Value::atom(atoms.class);
        if cls.is_empty() {
            attrs = attrs.map_dissoc(&cls_key);
        } else {
            attrs = attrs.map_assoc(cls_key, Value::string(&cls));
        }
        let id_key = Value::atom(atoms.id);
        let exp_id = attrs.map_get_atom(atoms.id);
        if exp_id.is_nil() {
            if let Some(sh_id) = parsed.id {
                attrs = attrs.map_assoc(id_key, Value::string(sh_id));
            }
        }
    }

    // Strip :key and :live/memo (O(1) zero-alloc when absent!)
    attrs = attrs.map_dissoc(&Value::atom(atoms.key));
    attrs = attrs.map_dissoc(&Value::atom(atoms.live_memo));

    // Splice & normalize children
    let mut flat = Vec::with_capacity(xs.len().saturating_sub(child_start));
    for c in &xs[child_start..] {
        splice_diff_one(rt, c, &mut flat)?;
    }
    let children = if is_table_section(parsed.tag) {
        parser_fixup_children(parsed.tag, flat)
    } else {
        flat
    };

    let mut out = Vec::with_capacity(2 + children.len());
    out.push(bare_tag);
    out.push(attrs);
    for c in &children {
        out.push(normalize_hiccup(rt, c)?);
    }
    Ok(Value::vec(out))
}


/// Eagerly realize any LazySeqs inside a Hiccup tree (exact mirror of `ui.style.tokens/realize`).
/// Leaves primitives untouched in O(1) and forces lazy seqs so `with-sheet` captures styles.
pub fn realize_tree(rt: &mut EvalRuntime, node: &Value) -> Result<Value, String> {
    if node.is_nil() || node.is_empty_list() {
        return Ok(if node.is_empty_list() { Value::nil() } else { node.clone() });
    }
    let Some(h) = node.as_heap() else {
        return Ok(node.clone());
    };
    match &h.payload {
        HeapPayload::Vec(xs) => {
            let items = xs.clone();
            let mut out = Vec::with_capacity(items.len());
            for item in &items {
                out.push(realize_tree(rt, item)?);
            }
            Ok(Value::vec(out))
        }
        HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. } => {
            let entries = node.map_entries();
            let mut has_nested = false;
            for (_, v) in &entries {
                if let Some(vh) = v.as_heap() {
                    if matches!(
                        vh.payload,
                        HeapPayload::Vec(_)
                            | HeapPayload::Cons(_, _)
                            | HeapPayload::LazySeq(_)
                            | HeapPayload::ChampMap(_)
                            | HeapPayload::ShapeMap { .. }
                    ) {
                        has_nested = true;
                        break;
                    }
                } else if v.is_empty_list() {
                    has_nested = true;
                    break;
                }
            }
            if !has_nested {
                return Ok(node.clone());
            }
            let mut m = Value::empty_map();
            for (k, v) in entries {
                let rv = realize_tree(rt, &v)?;
                m = m.map_assoc(k, rv);
            }
            Ok(m)
        }
        HeapPayload::Cons(head, tail) => {
            let hv = head.clone();
            let tv = tail.clone();
            let mut out = Vec::new();
            out.push(realize_tree(rt, &hv)?);
            let mut cur = tv;
            loop {
                if cur.is_nil() || cur.is_empty_list() {
                    break;
                }
                let forced = rt.force_lazy(&cur)?;
                if forced.is_nil() || forced.is_empty_list() {
                    break;
                }
                if let Some(ch) = forced.as_heap() {
                    if let HeapPayload::Cons(ch_h, ch_t) = &ch.payload {
                        let h2 = ch_h.clone();
                        let t2 = ch_t.clone();
                        out.push(realize_tree(rt, &h2)?);
                        cur = t2;
                        continue;
                    }
                }
                out.push(realize_tree(rt, &forced)?);
                break;
            }
            if out.is_empty() {
                Ok(Value::nil())
            } else {
                Ok(Value::list_from_slice(&out))
            }
        }
        HeapPayload::LazySeq(_) => {
            let forced = rt.force_lazy(node)?;
            if forced.is_nil() || forced.is_empty_list() {
                return Ok(Value::nil());
            }
            realize_tree(rt, &forced)
        }
        _ => Ok(node.clone()),
    }
}

// ============================================================================
// Frontier 3: Static Hiccup Pre-Compilation (`ec.html/compile-template`,
// `ec.html/render-template`, `ec.html/render-template-list`)
// ============================================================================
//
// Compiles a Hiccup template containing `[:hole i]` (HTML-escaped) and
// `[:raw-hole i]` (raw pre-rendered HTML) markers into a flat sequence of
// pre-escaped static UTF-8 slices interleaved with hole indices.
//
// At request time, rendering skips Hiccup vector/map allocation, tag parsing,
// attribute sorting, and static HTML escaping entirely — emitting straight
// into thread-local `HTML_BUF` via contiguous `memcpy` + hole escaping.

#[derive(Clone)]
pub enum TemplatePart {
    Static(Box<str>),
    HoleEscaped(usize),
    HoleRaw(usize),
}

pub struct CompiledTemplate {
    pub parts: Vec<TemplatePart>,
    pub min_len: usize,
}

struct TemplateBuilder {
    parts: Vec<TemplatePart>,
    cur: String,
    min_len: usize,
}

impl TemplateBuilder {
    fn new() -> Self {
        Self {
            parts: Vec::new(),
            cur: String::with_capacity(256),
            min_len: 0,
        }
    }
    #[inline]
    fn push_str(&mut self, s: &str) {
        self.cur.push_str(s);
    }
    #[inline]
    fn push_char(&mut self, c: char) {
        self.cur.push(c);
    }
    fn flush_static(&mut self) {
        if !self.cur.is_empty() {
            let s = std::mem::take(&mut self.cur);
            self.min_len += s.len();
            self.parts.push(TemplatePart::Static(s.into_boxed_str()));
        }
    }
    fn push_hole(&mut self, idx: usize, raw: bool) {
        self.flush_static();
        self.parts.push(if raw {
            TemplatePart::HoleRaw(idx)
        } else {
            TemplatePart::HoleEscaped(idx)
        });
    }
    fn finish(mut self) -> CompiledTemplate {
        self.flush_static();
        CompiledTemplate {
            parts: self.parts,
            min_len: self.min_len,
        }
    }
}

fn as_hole(v: &Value) -> Option<(usize, bool)> {
    let h = v.as_heap()?;
    let HeapPayload::Vec(xs) = &h.payload else { return None };
    if xs.len() != 2 {
        return None;
    }
    let tag_atom = xs[0].as_atom()?;
    let name = atom_name(tag_atom);
    let idx = xs[1].as_int()? as usize;
    match name.as_str() {
        "hole" => Some((idx, false)),
        "raw-hole" => Some((idx, true)),
        _ => None,
    }
}

fn compile_attrs_into(
    parsed: &ParsedTag<'_>,
    attrs: Option<&Value>,
    b: &mut TemplateBuilder,
) -> Result<(), String> {
    let entries: Vec<(Value, Value)> = match attrs {
        Some(m) => m.map_entries(),
        None => Vec::new(),
    };
    let mut explicit_id: Option<Value> = None;
    let mut explicit_class: Option<Value> = None;
    for (k, v) in &entries {
        let kn = key_short_name(k);
        if kn == "id" {
            explicit_id = Some(v.clone());
        } else if kn == "class" {
            explicit_class = Some(v.clone());
        }
    }

    // 1. id
    if let Some(id_val) = explicit_id {
        if let Some((idx, raw)) = as_hole(&id_val) {
            b.push_str(" id=\"");
            b.push_hole(idx, raw);
            b.push_char('"');
        } else if !id_val.is_nil() {
            b.push_str(" id=\"");
            escape_value_into(&id_val, &mut b.cur);
            b.push_char('"');
        }
    } else if let Some(sh_id) = parsed.id {
        b.push_str(" id=\"");
        escape_html_into(sh_id, &mut b.cur);
        b.push_char('"');
    }

    // 2. class
    let has_sh_cls = !parsed.classes.is_empty();
    let exp_is_hole = explicit_class.as_ref().and_then(as_hole);
    let has_exp_cls = exp_is_hole.is_some()
        || explicit_class
            .as_ref()
            .map(|v| !v.is_nil() && !value_to_display(v).is_empty())
            .unwrap_or(false);
    if has_sh_cls || has_exp_cls {
        b.push_str(" class=\"");
        let mut first = true;
        for c in &parsed.classes {
            if !first {
                b.push_char(' ');
            }
            first = false;
            escape_html_into(c, &mut b.cur);
        }
        if let Some((idx, raw)) = exp_is_hole {
            if !first {
                b.push_char(' ');
            }
            b.push_hole(idx, raw);
        } else if let Some(ref ec) = explicit_class {
            let s = value_to_display(ec);
            if !s.is_empty() {
                if !first {
                    b.push_char(' ');
                }
                escape_html_into(&s, &mut b.cur);
            }
        }
        b.push_char('"');
    }

    // 3. remaining attributes
    for (k, v) in &entries {
        if let Some(a) = k.as_atom() {
            let full = atom_name(a);
            if full == "live/region" {
                let j = json_encode(v)?;
                b.push_str(" data-live-region='");
                escape_html_into(&j, &mut b.cur);
                b.push_char('\'');
                continue;
            }
            if full == "live/memo" {
                continue;
            }
        }
        let kn = key_short_name(k);
        if kn == "id" || kn == "class" {
            continue;
        }
        if kn == "key" {
            b.push_str(" data-key=\"");
            if let Some((idx, raw)) = as_hole(v) {
                b.push_hole(idx, raw);
            } else {
                escape_value_into(v, &mut b.cur);
            }
            b.push_char('"');
            continue;
        }
        if let Some(ev) = kn.strip_prefix("on-") {
            if v.is_nil() || v.as_bool() == Some(false) {
                continue;
            }
            let j = json_encode(v)?;
            b.push_str(" data-ev-");
            b.push_str(ev);
            b.push_str("='");
            escape_sq_attr_into(&j, &mut b.cur);
            b.push_char('\'');
            continue;
        }
        if let Some((idx, raw)) = as_hole(v) {
            b.push_char(' ');
            b.push_str(&kn);
            b.push_str("=\"");
            b.push_hole(idx, raw);
            b.push_char('"');
            continue;
        }
        if let Some(bv) = v.as_bool() {
            if bv {
                b.push_char(' ');
                b.push_str(&kn);
            }
            continue;
        }
        if v.is_nil() {
            continue;
        }
        b.push_char(' ');
        b.push_str(&kn);
        b.push_str("=\"");
        escape_value_into(v, &mut b.cur);
        b.push_char('"');
    }
    Ok(())
}

fn compile_node_into(rt: &mut EvalRuntime, node: &Value, b: &mut TemplateBuilder) -> Result<(), String> {
    if node.is_nil() || node.is_empty_list() {
        return Ok(());
    }
    if let Some((idx, raw)) = as_hole(node) {
        b.push_hole(idx, raw);
        return Ok(());
    }
    let Some(h) = node.as_heap() else {
        escape_value_into(node, &mut b.cur);
        return Ok(());
    };
    match &h.payload {
        HeapPayload::Vec(xs) => {
            if xs.is_empty() {
                return Ok(());
            }
            let first = &xs[0];
            let Some(tag_atom) = first.as_atom() else {
                let items = xs.clone();
                for c in &items {
                    compile_node_into(rt, c, b)?;
                }
                return Ok(());
            };
            let (_, short) = kw_full_and_short(tag_atom);
            if short == "raw" {
                for c in &xs[1..] {
                    if let Some((idx, _)) = as_hole(c) {
                        b.push_hole(idx, true);
                    } else {
                        let s = value_to_display(c);
                        b.push_str(&s);
                    }
                }
                return Ok(());
            }
            if short == "<>" {
                let items = xs[1..].to_vec();
                for c in &items {
                    compile_node_into(rt, c, b)?;
                }
                return Ok(());
            }
            let parsed = parse_tag_str(&short);
            let (attrs, child_start) = if xs.len() > 1 && matches!(xs[1].as_heap().map(|h| &h.payload), Some(HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. })) {
                (Some(xs[1].clone()), 2usize)
            } else {
                (None, 1usize)
            };
            b.push_char('<');
            b.push_str(parsed.tag);
            compile_attrs_into(&parsed, attrs.as_ref(), b)?;
            b.push_char('>');
            if is_void_tag(parsed.tag) {
                return Ok(());
            }
            let raw_children = xs[child_start..].to_vec();
            let mut flat = Vec::with_capacity(raw_children.len());
            splice_children(rt, &raw_children, &mut flat)?;
            let children = if is_table_section(parsed.tag) {
                parser_fixup_children(parsed.tag, flat)
            } else {
                flat
            };
            if is_raw_text_tag(parsed.tag) {
                for c in &children {
                    if let Some((idx, _)) = as_hole(c) {
                        b.push_hole(idx, true);
                    } else {
                        let s = value_to_display(c);
                        b.push_str(&s);
                    }
                }
            } else {
                for c in &children {
                    compile_node_into(rt, c, b)?;
                }
            }
            b.push_str("</");
            b.push_str(parsed.tag);
            b.push_char('>');
            Ok(())
        }
        HeapPayload::Cons(_, _) | HeapPayload::LazySeq(_) => {
            let mut flat = Vec::new();
            splice_one(rt, node, &mut flat)?;
            for c in &flat {
                compile_node_into(rt, c, b)?;
            }
            Ok(())
        }
        _ => {
            escape_value_into(node, &mut b.cur);
            Ok(())
        }
    }
}

fn template_registry() -> &'static std::sync::Mutex<Vec<std::sync::Arc<CompiledTemplate>>> {
    static REG: OnceLock<std::sync::Mutex<Vec<std::sync::Arc<CompiledTemplate>>>> = OnceLock::new();
    REG.get_or_init(|| std::sync::Mutex::new(Vec::new()))
}

pub fn compile_template_value(rt: &mut EvalRuntime, hiccup: &Value) -> Result<Value, String> {
    let mut b = TemplateBuilder::new();
    compile_node_into(rt, hiccup, &mut b)?;
    let tmpl = std::sync::Arc::new(b.finish());
    let mut reg = template_registry().lock().unwrap();
    let id = reg.len() as i64;
    reg.push(tmpl);
    Ok(Value::int(id))
}

#[inline]
fn raw_value_into(v: &Value, out: &mut String) {
    let mut scratch = [0u8; 5];
    if let Some(s) = v.as_str(&mut scratch) {
        out.push_str(s);
    } else if let Some(n) = v.as_int() {
        let _ = write!(out, "{}", n);
    } else if !v.is_nil() {
        let _ = write!(out, "{}", v);
    }
}

#[inline]
fn render_compiled_into(tmpl: &CompiledTemplate, vals: &[Value], out: &mut String) {
    for part in &tmpl.parts {
        match part {
            TemplatePart::Static(s) => out.push_str(s),
            TemplatePart::HoleEscaped(i) => {
                if let Some(v) = vals.get(*i) {
                    escape_value_into(v, out);
                }
            }
            TemplatePart::HoleRaw(i) => {
                if let Some(v) = vals.get(*i) {
                    raw_value_into(v, out);
                }
            }
        }
    }
}

pub fn render_template_value(tmpl_id: i64, vals_v: &Value) -> Result<Value, String> {
    let tmpl = {
        let reg = template_registry().lock().unwrap();
        reg.get(tmpl_id as usize)
            .cloned()
            .ok_or_else(|| format!("ec.html/render-template: unknown template id {}", tmpl_id))?
    };
    let vals_slice: &[Value] = match vals_v.as_heap().map(|h| &h.payload) {
        Some(HeapPayload::Vec(xs)) => xs.as_slice(),
        _ => &[],
    };
    Ok(HTML_BUF.with(|cell| {
        let mut buf = cell.borrow_mut();
        buf.clear();
        let need = tmpl.min_len + 64;
        let cap = buf.capacity();
        if cap < need {
            buf.reserve(need - cap);
        }
        render_compiled_into(&tmpl, vals_slice, &mut buf);
        Value::string(&buf)
    }))
}

pub fn render_template_list_value(tmpl_id: i64, rows_v: &Value) -> Result<Value, String> {
    let tmpl = {
        let reg = template_registry().lock().unwrap();
        reg.get(tmpl_id as usize)
            .cloned()
            .ok_or_else(|| format!("ec.html/render-template-list: unknown template id {}", tmpl_id))?
    };
    let rows: &[Value] = match rows_v.as_heap().map(|h| &h.payload) {
        Some(HeapPayload::Vec(xs)) => xs.as_slice(),
        _ => &[],
    };
    Ok(HTML_BUF.with(|cell| {
        let mut buf = cell.borrow_mut();
        buf.clear();
        let est = rows.len() * (tmpl.min_len + 32);
        let cap = buf.capacity();
        if cap < est {
            buf.reserve(est - cap);
        }
        for row in rows {
            if let Some(h) = row.as_heap() {
                if let HeapPayload::Vec(vals) = &h.payload {
                    render_compiled_into(&tmpl, vals, &mut buf);
                }
            }
        }
        Value::string(&buf)
    }))
}
