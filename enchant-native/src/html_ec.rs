//! Native Zero-Crate Hiccup -> HTML Renderer (`ec.html/render`, `ec.html/escape`).
//!
//! Byte-exact semantic mirror of `priv/lib/live/hiccup.bl`, writing directly into a
//! single pre-allocated UTF-8 `String` buffer with zero intermediate string/list
//! allocations per node.

use crate::host_ec::json_encode;
use crate::macro_eval::EvalRuntime;
use crate::value::{atom_name, AtomId, HeapPayload, Value};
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
        if let Some(s) = v.as_str_owned() {
            escape_html_into(&s, out);
        } else if let Some(n) = v.as_int() {
            let _ = write!(out, "{}", n);
        } else {
            let s = format!("{}", v);
            escape_html_into(&s, out);
        }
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
    if let Some(s) = node.as_str_owned() {
        out.push_str(&s);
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
    if let Some(s) = node.as_str_owned() {
        escape_html_into(&s, out);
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
                        let raw_children: Vec<Value> = xs[child_start..].to_vec();
                        for c in &raw_children {
                            render_raw_child(rt, c, out)?;
                        }
                    } else if is_table_section(parsed.tag) {
                        let raw_children: Vec<Value> = xs[child_start..].to_vec();
                        let mut flat = Vec::with_capacity(raw_children.len());
                        splice_children(rt, &raw_children, &mut flat)?;
                        let fixed = parser_fixup_children(parsed.tag, flat);
                        for c in &fixed {
                            render_node_into(rt, c, out)?;
                        }
                    } else {
                        let children: Vec<Value> = xs[child_start..].to_vec();
                        for c in &children {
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
                    let children = xs.clone();
                    for c in &children {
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
    let mut out = String::with_capacity(4096);
    render_node_into(rt, node, &mut out)?;
    Ok(out)
}


/// Eagerly realize any LazySeqs inside a Hiccup tree (exact mirror of `loom.token/realize`).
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
