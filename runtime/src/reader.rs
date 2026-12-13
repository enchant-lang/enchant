//! Zero-copy UTF-8 byte-slice Enchant reader into a reusable flat arena.
//!
//! Eliminates charlist allocation (16-24 bytes/char) and per-node position map
//! allocation (70k+ map lookups/file). Every node is stored
//! in a contiguous arena with a separate cold Span(u32, u32) table; line/col are
//! computed lazily via binary search on the newline offset index only when queried.

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct FormId(pub u32);

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Span {
    pub start: u32,
    pub len: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SliceRef {
    pub start: u32,
    pub len: u32,
    /// false => slice into source bytes (zero-copy); true => slice into arena.extra_bytes
    pub in_extra: bool,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum FormKind {
    Nil,
    Bool(bool),
    Int(i64),
    Float(f64),
    /// BigInt, Decimal, or Ratio stored as exact source lexeme slice
    BigNum(SliceRef),
    Char(u32),
    Str(SliceRef),
    Regex(SliceRef),
    Keyword(SliceRef),
    Symbol(SliceRef),
    List { start: u32, len: u32 },
    Vector { start: u32, len: u32 },
    /// Map elements stored flat [k0, v0, k1, v1, ...] in children pool
    Map { start: u32, len: u32 },
    Set { start: u32, len: u32 },
    /// Meta wrapper: ^meta target
    Meta { meta: FormId, target: FormId },
    /// Tagged literal: #tag payload
    Tagged { tag: SliceRef, payload: FormId },
}

/// Lazy newline offset table: computes (line, col) in O(log L) ONLY when requested.
pub struct LineIndex {
    newlines: Vec<u32>,
}

impl LineIndex {
    pub fn build(src: &[u8]) -> Self {
        let mut newlines = Vec::with_capacity(src.len() / 32 + 1);
        for (i, &b) in src.iter().enumerate() {
            if b == b'\n' {
                newlines.push(i as u32);
            }
        }
        Self { newlines }
    }

    pub fn line_col(&self, offset: u32) -> (u32, u32) {
        let idx = self.newlines.partition_point(|&nl| nl < offset);
        let line = (idx + 1) as u32;
        let line_start = if idx == 0 {
            0
        } else {
            self.newlines[idx - 1] + 1
        };
        let col = (offset - line_start) + 1;
        (line, col)
    }
}

/// Reusable bump arena for reading Enchant source files.
pub struct ReaderArena {
    pub forms: Vec<FormKind>,
    pub spans: Vec<Span>,
    pub children: Vec<FormId>,
    pub extra_bytes: Vec<u8>,
}

impl ReaderArena {
    pub fn new() -> Self {
        Self {
            forms: Vec::with_capacity(16384),
            spans: Vec::with_capacity(16384),
            children: Vec::with_capacity(32768),
            extra_bytes: Vec::with_capacity(8192),
        }
    }

    /// O(1) reset between compilation units—zero allocator churn!
    pub fn reset(&mut self) {
        self.forms.clear();
        self.spans.clear();
        self.children.clear();
        self.extra_bytes.clear();
    }

    #[inline]
    pub fn push_form(&mut self, kind: FormKind, span: Span) -> FormId {
        let id = FormId(self.forms.len() as u32);
        self.forms.push(kind);
        self.spans.push(span);
        id
    }

    #[inline]
    pub fn push_children(&mut self, items: &[FormId]) -> (u32, u32) {
        let start = self.children.len() as u32;
        self.children.extend_from_slice(items);
        (start, items.len() as u32)
    }

    #[inline]
    pub fn push_extra_str(&mut self, s: &[u8]) -> SliceRef {
        let start = self.extra_bytes.len() as u32;
        self.extra_bytes.extend_from_slice(s);
        SliceRef {
            start,
            len: s.len() as u32,
            in_extra: true,
        }
    }

    #[inline]
    pub fn slice_str<'a>(&'a self, src: &'a [u8], r: SliceRef) -> &'a str {
        let bytes = if r.in_extra {
            &self.extra_bytes[r.start as usize..(r.start + r.len) as usize]
        } else {
            &src[r.start as usize..(r.start + r.len) as usize]
        };
        std::str::from_utf8(bytes).unwrap_or("")
    }

    #[inline]
    pub fn child_slice(&self, start: u32, len: u32) -> &[FormId] {
        &self.children[start as usize..(start + len) as usize]
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum FormBalance {
    Empty,
    Incomplete,
    Complete,
    Invalid(String),
}

/// Ask the language reader without resolving names or evaluating reader forms.
pub fn check_form_balance(src: &str) -> FormBalance {
    match Reader::read_all(src.as_bytes(), &mut ReaderArena::new()) {
        Ok(forms) if forms.is_empty() => FormBalance::Empty,
        Ok(_) => FormBalance::Complete,
        Err(err) if err.incomplete => FormBalance::Incomplete,
        Err(err) => FormBalance::Invalid(err.msg),
    }
}

#[derive(Debug)]
pub struct ReadError {
    pub incomplete: bool,
    pub offset: u32,
    pub msg: String,
}

#[inline]
fn is_ws(b: u8) -> bool {
    matches!(b, b' ' | b'\t' | b'\n' | b'\r' | b',' | 0x0B | 0x0C)
}

#[inline]
fn is_delim(b: u8) -> bool {
    is_ws(b)
        || matches!(
            b,
            b'(' | b')' | b'[' | b']' | b'{' | b'}' | b'"' | b';' | b'^' | b'@' | b'`'
        )
}

pub struct Reader<'a> {
    source: Option<&'a str>,
    src: &'a [u8],
    pos: usize,
    arena: &'a mut ReaderArena,
}

impl<'a> Reader<'a> {
    pub fn read_all(src: &'a [u8], arena: &'a mut ReaderArena) -> Result<Vec<FormId>, ReadError> {
        let mut r = Self { source: None, src, pos: 0, arena };
        // Handle shebang #!...
        if r.src.starts_with(b"#!") {
            while r.pos < r.src.len() && r.src[r.pos] != b'\n' {
                r.pos += 1;
            }
        }
        let mut top = Vec::with_capacity(64);
        loop {
            r.skip_ws();
            if r.pos >= r.src.len() {
                break;
            }
            r.read_form_into(&mut top)?;
        }
        Ok(top)
    }

    fn err(&self, msg: impl Into<String>) -> ReadError {
        ReadError {
            incomplete: false,
            offset: self.pos as u32,
            msg: msg.into(),
        }
    }

    fn incomplete(&self, msg: impl Into<String>) -> ReadError {
        ReadError { incomplete: true, ..self.err(msg) }
    }

    #[inline]
    fn skip_ws(&mut self) {
        let bytes = self.src;
        let len = bytes.len();
        let mut i = self.pos;
        while i < len {
            let b = bytes[i];
            if is_ws(b) {
                i += 1;
            } else if b == b';' {
                i += 1;
                while i < len && bytes[i] != b'\n' {
                    i += 1;
                }
            } else if b == b'#' && i + 1 < len && bytes[i + 1] == b'!' {
                i += 2;
                while i < len && bytes[i] != b'\n' {
                    i += 1;
                }
            } else {
                break;
            }
        }
        self.pos = i;
    }

    fn read_form(&mut self) -> Result<Option<FormId>, ReadError> {
        self.skip_ws();
        if self.pos >= self.src.len() {
            return Ok(None);
        }
        let start = self.pos;
        let b = self.src[self.pos];
        match b {
            b'(' => {
                self.pos += 1;
                let items = self.read_delimited(b')')?;
                let (s, l) = self.arena.push_children(&items);
                Ok(Some(self.arena.push_form(
                    FormKind::List { start: s, len: l },
                    Span {
                        start: start as u32,
                        len: (self.pos - start) as u32,
                    },
                )))
            }
            b'[' => {
                self.pos += 1;
                let items = self.read_delimited(b']')?;
                let (s, l) = self.arena.push_children(&items);
                Ok(Some(self.arena.push_form(
                    FormKind::Vector { start: s, len: l },
                    Span {
                        start: start as u32,
                        len: (self.pos - start) as u32,
                    },
                )))
            }
            b'{' => {
                self.pos += 1;
                let items = self.read_delimited(b'}')?;
                let (s, l) = self.arena.push_children(&items);
                Ok(Some(self.arena.push_form(
                    FormKind::Map { start: s, len: l },
                    Span {
                        start: start as u32,
                        len: (self.pos - start) as u32,
                    },
                )))
            }
            b')' | b']' | b'}' => Err(self.err(format!("unexpected closer '{}'", b as char))),
            b'"' => {
                let sref = self.read_string_literal()?;
                Ok(Some(self.arena.push_form(
                    FormKind::Str(sref),
                    Span {
                        start: start as u32,
                        len: (self.pos - start) as u32,
                    },
                )))
            }
            b'\'' => {
                self.pos += 1;
                self.wrap_prefix("quote", start)
            }
            b'`' => {
                self.pos += 1;
                self.wrap_prefix("syntax-quote", start)
            }
            b'~' => {
                self.pos += 1;
                if self.pos < self.src.len() && self.src[self.pos] == b'@' {
                    self.pos += 1;
                    self.wrap_prefix("unquote-splicing", start)
                } else {
                    self.wrap_prefix("unquote", start)
                }
            }
            b'@' => {
                self.pos += 1;
                self.wrap_prefix("deref", start)
            }
            b'^' => {
                self.pos += 1;
                let meta = self.read_required_form("metadata")?;
                let target = self.read_required_form("metadata target")?;
                Ok(Some(self.arena.push_form(
                    FormKind::Meta { meta, target },
                    Span {
                        start: start as u32,
                        len: (self.pos - start) as u32,
                    },
                )))
            }
            b'#' => self.read_dispatch(start),
            b'\\' => self.read_char_literal(start).map(Some),
            b':' if self.pos + 1 < self.src.len() && self.src[self.pos + 1] == b'"' => {
                self.pos += 1; // skip ':'
                let sref = self.read_string_literal()?;
                Ok(Some(self.arena.push_form(
                    FormKind::Keyword(sref),
                    Span {
                        start: start as u32,
                        len: (self.pos - start) as u32,
                    },
                )))
            }
            _ => self.read_atom(start).map(Some),
        }
    }

    fn read_required_form(&mut self, ctx: &str) -> Result<FormId, ReadError> {
        loop {
            self.skip_ws();
            if self.pos >= self.src.len() {
                return Err(self.incomplete(format!("EOF while expecting {}", ctx)));
            }
            if let Some(f) = self.read_form()? {
                return Ok(f);
            }
        }
    }

    fn wrap_prefix(&mut self, sym_name: &str, start: usize) -> Result<Option<FormId>, ReadError> {
        let inner = self.read_required_form(sym_name)?;
        let sym_ref = self.arena.push_extra_str(sym_name.as_bytes());
        let sym_id = self.arena.push_form(
            FormKind::Symbol(sym_ref),
            Span {
                start: start as u32,
                len: 1,
            },
        );
        let (cs, cl) = self.arena.push_children(&[sym_id, inner]);
        Ok(Some(self.arena.push_form(
            FormKind::List { start: cs, len: cl },
            Span {
                start: start as u32,
                len: (self.pos - start) as u32,
            },
        )))
    }

    fn read_form_into(&mut self, out: &mut Vec<FormId>) -> Result<(), ReadError> {
        self.skip_ws();
        if self.pos >= self.src.len() {
            return Ok(());
        }
        if self.src[self.pos] == b'#'
            && self.pos + 2 < self.src.len()
            && self.src[self.pos + 1] == b'?'
            && self.src[self.pos + 2] == b'@'
        {
            self.pos += 3; // skip "#?@"
            self.skip_ws();
            let list_id = self.read_required_form("splicing reader conditional")?;
            if let Some(chosen) = self.select_reader_conditional(list_id) {
                match self.arena.forms[chosen.0 as usize] {
                    FormKind::List { start: cs, len: cl }
                    | FormKind::Vector { start: cs, len: cl } => {
                        let elems: Vec<FormId> = self.arena.child_slice(cs, cl).to_vec();
                        out.extend(elems);
                    }
                    _ => out.push(chosen),
                }
            }
            return Ok(());
        }
        if let Some(f) = self.read_form()? {
            out.push(f);
        }
        Ok(())
    }

    fn select_reader_conditional(&self, list_id: FormId) -> Option<FormId> {
        if let FormKind::List { start: cs, len: cl } = self.arena.forms[list_id.0 as usize] {
            let elems = self.arena.child_slice(cs, cl);
            let mut ec: Option<FormId> = None;
            let mut default: Option<FormId> = None;
            let mut i = 0;
            while i + 1 < elems.len() {
                if let FormKind::Keyword(kref) = self.arena.forms[elems[i].0 as usize] {
                    let kw = self.arena.slice_str(self.src, kref);
                    match kw {
                        "ec" if ec.is_none() => ec = Some(elems[i + 1]),
                        "default" if default.is_none() => default = Some(elems[i + 1]),
                        _ => {}
                    }
                }
                i += 2;
            }
            ec.or(default)
        } else {
            Some(list_id)
        }
    }

    fn read_delimited(&mut self, closer: u8) -> Result<Vec<FormId>, ReadError> {
        let mut items = Vec::with_capacity(8);
        loop {
            self.skip_ws();
            if self.pos >= self.src.len() {
                return Err(self.incomplete(format!("unterminated collection, expected '{}'", closer as char)));
            }
            if self.src[self.pos] == closer {
                self.pos += 1;
                return Ok(items);
            }
            self.read_form_into(&mut items)?;
        }
    }

    fn read_string_literal(&mut self) -> Result<SliceRef, ReadError> {
        // Expect opening '"'
        self.pos += 1;
        let content_start = self.pos;
        let bytes = self.src;
        let len = bytes.len();
        let mut has_escape = false;
        while self.pos < len {
            let b = bytes[self.pos];
            if b == b'"' {
                let content_end = self.pos;
                self.pos += 1;
                if !has_escape {
                    return Ok(SliceRef {
                        start: content_start as u32,
                        len: (content_end - content_start) as u32,
                        in_extra: false,
                    });
                }
                // Unescape into extra_bytes
                let unescaped = self.unescape(&bytes[content_start..content_end]);
                return Ok(self.arena.push_extra_str(&unescaped));
            }
            if b == b'\\' {
                has_escape = true;
                self.pos += 2;
            } else {
                self.pos += 1;
            }
        }
        Err(self.incomplete("unterminated string literal"))
    }

    fn unescape(&self, raw: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(raw.len());
        let mut i = 0;
        while i < raw.len() {
            if raw[i] == b'\\' && i + 1 < raw.len() {
                match raw[i + 1] {
                    b'n' => out.push(b'\n'),
                    b'r' => out.push(b'\r'),
                    b't' => out.push(b'\t'),
                    b'\\' => out.push(b'\\'),
                    b'"' => out.push(b'"'),
                    b'b' => out.push(0x08),
                    b'f' => out.push(0x0C),
                    b'u' if i + 5 < raw.len() => {
                        if let Ok(hex) = std::str::from_utf8(&raw[i + 2..i + 6]) {
                            if let Ok(cp) = u32::from_str_radix(hex, 16) {
                                if let Some(ch) = char::from_u32(cp) {
                                    let mut buf = [0u8; 4];
                                    out.extend_from_slice(ch.encode_utf8(&mut buf).as_bytes());
                                    i += 6;
                                    continue;
                                }
                            }
                        }
                        out.push(b'u');
                    }
                    other => out.push(other),
                }
                i += 2;
            } else {
                out.push(raw[i]);
                i += 1;
            }
        }
        out
    }

    fn read_regex_literal(&mut self) -> Result<SliceRef, ReadError> {
        self.pos += 1; // skip '"'
        let start = self.pos;
        let bytes = self.src;
        while self.pos < bytes.len() {
            let b = bytes[self.pos];
            if b == b'"' {
                let end = self.pos;
                self.pos += 1;
                return Ok(SliceRef {
                    start: start as u32,
                    len: (end - start) as u32,
                    in_extra: false,
                });
            }
            if b == b'\\' {
                self.pos += 2;
            } else {
                self.pos += 1;
            }
        }
        Err(self.incomplete("unterminated regex literal"))
    }

    fn read_raw_pipe_string(&mut self) -> Result<SliceRef, ReadError> {
        let mut pipes = 0usize;
        while self.pos < self.src.len() && self.src[self.pos] == b'|' {
            pipes += 1;
            self.pos += 1;
        }
        let body_start = self.pos;
        while self.pos < self.src.len() {
            if self.src[self.pos] == b'|' {
                let mut run = 0;
                while self.pos + run < self.src.len() && self.src[self.pos + run] == b'|' {
                    run += 1;
                }
                if run == pipes {
                    let body_end = self.pos;
                    self.pos += pipes;
                    return Ok(SliceRef {
                        start: body_start as u32,
                        len: (body_end - body_start) as u32,
                        in_extra: false,
                    });
                }
                self.pos += run;
            } else {
                self.pos += 1;
            }
        }
        Err(self.incomplete("unterminated raw #|...| string"))
    }

    fn read_dispatch(&mut self, start: usize) -> Result<Option<FormId>, ReadError> {
        self.pos += 1; // skip '#'
        if self.pos >= self.src.len() {
            let sref = SliceRef {
                start: start as u32,
                len: 1,
                in_extra: false,
            };
            return Ok(Some(self.arena.push_form(
                FormKind::Symbol(sref),
                Span {
                    start: start as u32,
                    len: 1,
                },
            )));
        }
        match self.src[self.pos] {
            b'{' => {
                self.pos += 1;
                let items = self.read_delimited(b'}')?;
                let (s, l) = self.arena.push_children(&items);
                Ok(Some(self.arena.push_form(
                    FormKind::Set { start: s, len: l },
                    Span {
                        start: start as u32,
                        len: (self.pos - start) as u32,
                    },
                )))
            }
            b'(' => {
                self.pos += 1;
                let items = self.read_delimited(b')')?;
                // Wrap as (#fn-lit ...) tagged list for ANF desugaring
                let tag = self.arena.push_extra_str(b"__anon_fn__");
                let tag_id = self.arena.push_form(
                    FormKind::Symbol(tag),
                    Span {
                        start: start as u32,
                        len: 2,
                    },
                );
                let mut all = Vec::with_capacity(items.len() + 1);
                all.push(tag_id);
                all.extend(items);
                let (s, l) = self.arena.push_children(&all);
                Ok(Some(self.arena.push_form(
                    FormKind::List { start: s, len: l },
                    Span {
                        start: start as u32,
                        len: (self.pos - start) as u32,
                    },
                )))
            }
            b'_' => {
                self.pos += 1;
                // Stacked #_ #_ a b: discard one real form
                let _ = self.read_required_form("#_ discard")?;
                Ok(None)
            }
            b'\'' => {
                self.pos += 1;
                self.wrap_prefix("var", start)
            }
            b'"' => {
                let r = self.read_regex_literal()?;
                Ok(Some(self.arena.push_form(
                    FormKind::Regex(r),
                    Span {
                        start: start as u32,
                        len: (self.pos - start) as u32,
                    },
                )))
            }
            b'|' => {
                let s = self.read_raw_pipe_string()?;
                Ok(Some(self.arena.push_form(
                    FormKind::Str(s),
                    Span {
                        start: start as u32,
                        len: (self.pos - start) as u32,
                    },
                )))
            }
            b'#' => {
                // Symbolic float values: ##Inf, ##-Inf, ##NaN
                self.pos += 1;
                let sym_start = self.pos;
                while self.pos < self.src.len() && !is_delim(self.src[self.pos]) {
                    self.pos += 1;
                }
                let tok = std::str::from_utf8(&self.src[sym_start..self.pos]).unwrap_or("");
                let val = match tok {
                    "Inf" => f64::INFINITY,
                    "-Inf" => f64::NEG_INFINITY,
                    "NaN" => f64::NAN,
                    other => return Err(self.err(format!("unknown symbolic value ##{}", other))),
                };
                Ok(Some(self.arena.push_form(
                    FormKind::Float(val),
                    Span {
                        start: start as u32,
                        len: (self.pos - start) as u32,
                    },
                )))
            }
            b'?' => {
                self.pos += 1;
                if self.pos < self.src.len() && self.src[self.pos] == b'@' {
                    self.pos += 1;
                }
                self.skip_ws();
                let list_id = self.read_required_form("reader conditional")?;
                // Select :ec or :default branch if present
                Ok(self.select_reader_conditional(list_id))
            }
            b':' => {
                // Namespaced map #:ns{...} or #::{...}
                self.pos += 1;
                let ns_start = self.pos;
                while self.pos < self.src.len() && !is_delim(self.src[self.pos]) {
                    self.pos += 1;
                }
                let tag = SliceRef {
                    start: ns_start as u32,
                    len: (self.pos - ns_start) as u32,
                    in_extra: false,
                };
                self.skip_ws();
                let map_id = self.read_required_form("namespaced map")?;
                Ok(Some(self.arena.push_form(
                    FormKind::Tagged {
                        tag,
                        payload: map_id,
                    },
                    Span {
                        start: start as u32,
                        len: (self.pos - start) as u32,
                    },
                )))
            }
            _ => {
                // #tag|raw| or #tag form
                let tag_start = self.pos;
                while self.pos < self.src.len()
                    && !is_delim(self.src[self.pos])
                    && self.src[self.pos] != b'|'
                {
                    self.pos += 1;
                }
                let tag_end = self.pos;
                if tag_end == tag_start {
                    let sref = SliceRef {
                        start: start as u32,
                        len: 1,
                        in_extra: false,
                    };
                    return Ok(Some(self.arena.push_form(
                        FormKind::Symbol(sref),
                        Span {
                            start: start as u32,
                            len: 1,
                        },
                    )));
                }
                let tag = SliceRef {
                    start: tag_start as u32,
                    len: (tag_end - tag_start) as u32,
                    in_extra: false,
                };
                if self.pos < self.src.len() && self.src[self.pos] == b'|' {
                    let raw = self.read_raw_pipe_string()?;
                    let str_id = self.arena.push_form(
                        FormKind::Str(raw),
                        Span {
                            start: tag_end as u32,
                            len: (self.pos - tag_end) as u32,
                        },
                    );
                    return Ok(Some(self.arena.push_form(
                        FormKind::Tagged {
                            tag,
                            payload: str_id,
                        },
                        Span {
                            start: start as u32,
                            len: (self.pos - start) as u32,
                        },
                    )));
                }
                let payload = self.read_required_form("tagged literal")?;
                Ok(Some(self.arena.push_form(
                    FormKind::Tagged { tag, payload },
                    Span {
                        start: start as u32,
                        len: (self.pos - start) as u32,
                    },
                )))
            }
        }
    }

    fn read_char_literal(&mut self, start: usize) -> Result<FormId, ReadError> {
        self.pos += 1; // skip '\'
        if self.pos >= self.src.len() {
            return Err(self.incomplete("EOF after \\"));
        }
        let cstart = self.pos;
        // Consume first UTF-8 scalar
        let rest = if let Some(text) = self.source {
            let rest = text.get((self.pos - (self.src.len() - text.len()))..).ok_or_else(|| self.err("bad utf8"))?;
            rest
        } else {
            let rest = std::str::from_utf8(&self.src[self.pos..]).map_err(|_| self.err("bad utf8"))?;
            self.source = Some(rest);
            rest
        };
        let first_ch = rest.chars().next().unwrap();
        self.pos += first_ch.len_utf8();
        while self.pos < self.src.len() && !is_delim(self.src[self.pos]) {
            self.pos += 1;
        }
        let tok = std::str::from_utf8(&self.src[cstart..self.pos]).unwrap_or("");
        let code = match tok {
            "newline" => '\n' as u32,
            "space" => ' ' as u32,
            "tab" => '\t' as u32,
            "return" => '\r' as u32,
            "backspace" => 0x08,
            "formfeed" => 0x0C,
            s if s.starts_with('u') && s.len() == 5 => {
                u32::from_str_radix(&s[1..], 16).unwrap_or(first_ch as u32)
            }
            _ => first_ch as u32,
        };
        Ok(self.arena.push_form(
            FormKind::Char(code),
            Span {
                start: start as u32,
                len: (self.pos - start) as u32,
            },
        ))
    }

    fn read_atom(&mut self, start: usize) -> Result<FormId, ReadError> {
        let bytes = self.src;
        let len = bytes.len();
        while self.pos < len && !is_delim(bytes[self.pos]) {
            self.pos += 1;
        }
        let end = self.pos;
        if end == start {
            return Err(self.err(format!("unexpected byte 0x{:02x}", bytes[start])));
        }
        let tok = std::str::from_utf8(&bytes[start..end]).map_err(|_| self.err("invalid utf-8"))?;
        let span = Span {
            start: start as u32,
            len: (end - start) as u32,
        };
        let kind = match tok {
            "nil" => FormKind::Nil,
            "true" => FormKind::Bool(true),
            "false" => FormKind::Bool(false),
            _ if tok.starts_with(':') => {
                let kstart = if tok.starts_with("::") {
                    start + 2
                } else {
                    start + 1
                };
                FormKind::Keyword(SliceRef {
                    start: kstart as u32,
                    len: (end - kstart) as u32,
                    in_extra: false,
                })
            }
            _ => {
                let b0 = bytes[start];
                let maybe_num = b0.is_ascii_digit()
                    || ((b0 == b'-' || b0 == b'+')
                        && start + 1 < end
                        && bytes[start + 1].is_ascii_digit());
                if maybe_num {
                    if let Some(k) = parse_number(tok, start, end) {
                        k
                    } else {
                        FormKind::Symbol(SliceRef {
                            start: start as u32,
                            len: (end - start) as u32,
                            in_extra: false,
                        })
                    }
                } else {
                    FormKind::Symbol(SliceRef {
                        start: start as u32,
                        len: (end - start) as u32,
                        in_extra: false,
                    })
                }
            }
        };
        Ok(self.arena.push_form(kind, span))
    }
}

fn parse_number(tok: &str, start: usize, end: usize) -> Option<FormKind> {
    if tok.ends_with('M') || tok.ends_with('N') {
        return Some(FormKind::BigNum(SliceRef {
            start: start as u32,
            len: (end - start) as u32,
            in_extra: false,
        }));
    }
    if tok.contains('/') {
        // Ratio like 1/2, -3/4, or arbitrary-precision integer ratios
        let mut parts = tok.split('/');
        if let (Some(a), Some(b), None) = (parts.next(), parts.next(), parts.next()) {
            let a_digs = a.strip_prefix('-').or_else(|| a.strip_prefix('+')).unwrap_or(a);
            if !a_digs.is_empty()
                && a_digs.bytes().all(|c| c.is_ascii_digit())
                && !b.is_empty()
                && b.bytes().all(|c| c.is_ascii_digit())
            {
                return Some(FormKind::BigNum(SliceRef {
                    start: start as u32,
                    len: (end - start) as u32,
                    in_extra: false,
                }));
            }
        }
        return None;
    }
    let clean = tok.strip_prefix('+').unwrap_or(tok);
    if let Some(hex) = clean
        .strip_prefix("0x")
        .or_else(|| clean.strip_prefix("0X"))
    {
        return i64::from_str_radix(hex, 16)
            .ok()
            .map(FormKind::Int)
            .or_else(|| {
                Some(FormKind::BigNum(SliceRef {
                    start: start as u32,
                    len: (end - start) as u32,
                    in_extra: false,
                }))
            });
    }
    if let Some(hex) = clean
        .strip_prefix("-0x")
        .or_else(|| clean.strip_prefix("-0X"))
    {
        return i64::from_str_radix(hex, 16)
            .ok()
            .map(|n| FormKind::Int(-n));
    }
    if let Some(rpos) = clean.find(['r', 'R']) {
        let neg = clean.starts_with('-');
        let rstr = if neg { &clean[1..rpos] } else { &clean[..rpos] };
        if let Ok(radix) = rstr.parse::<u32>() {
            if (2..=36).contains(&radix) {
                if let Ok(v) = i64::from_str_radix(&clean[rpos + 1..], radix) {
                    return Some(FormKind::Int(if neg { -v } else { v }));
                }
            }
        }
    }
    if let Ok(n) = clean.parse::<i64>() {
        return Some(FormKind::Int(n));
    }
    if clean.contains('.') || clean.contains('e') || clean.contains('E') {
        if let Ok(f) = clean.parse::<f64>() {
            return Some(FormKind::Float(f));
        }
    }
    // Check if pure digits (BigInt overflow of i64)
    let digits = clean.strip_prefix('-').unwrap_or(clean);
    if !digits.is_empty() && digits.bytes().all(|b| b.is_ascii_digit()) {
        return Some(FormKind::BigNum(SliceRef {
            start: start as u32,
            len: (end - start) as u32,
            in_extra: false,
        }));
    }
    None
}

#[cfg(test)]
mod reader_interval_tests {
    use super::*;

    #[test]
    fn first_character_keeps_suffix_error_and_ignores_prior_comment_bytes() {
        let mut a = ReaderArena::new();
        let err = Reader::read_all(b"7 \\a \\b ;\xff", &mut a).unwrap_err();
        assert_eq!((err.offset, err.msg.as_str(), err.incomplete), (3, "bad utf8", false));
        assert_eq!(a.forms, vec![FormKind::Int(7)]);
        a.reset();
        let input = b";\xff\n\\\xce\xbb \\a \\newline \\\xf0\x9f\x98\x80";
        let ids = Reader::read_all(input, &mut a).unwrap();
        assert_eq!(ids.len(), 4);
        let expected = ['λ', 'a', '\n', '😀'].map(|c| FormKind::Char(c as u32));
        assert_eq!(a.forms.as_slice(), expected.as_slice());
        a.reset();
        let err = Reader::read_all(b"\\a \\", &mut a).unwrap_err();
        assert!(err.incomplete);
        assert_eq!(a.forms, vec![FormKind::Char(97)]);
    }
}
