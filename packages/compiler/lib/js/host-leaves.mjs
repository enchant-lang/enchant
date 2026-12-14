// packages/compiler/lib/js/host-leaves.mjs — the leaves core.bl and rt.bl reach when they
// are COMPILED to JS (PLAN-163 U2): Erlang BIFs and Elixir/BeamLisp host
// module functions, each with the BEAM's answer on the JS value model.
//
// Every answer here was measured on the BEAM first (2026-10-04,
// ~/tmp/bljs/sh/leafprobe.bl) — `(String/split "a,b,,c" ",")` is
// ("a" "b" "" "c"), `(erlang/max 1 2.0)` is 2.0, `(erlang/bnot 5)` -6 — and
// tests/js/eval/leaves.bl pins them as a differential.
//
// THE TAG PROTOCOL (PLAN-163 U2 contract C1). rt.bl classifies a host value
// the BEAM way: a struct is a map whose `:__struct__` names its module, and the
// ONE kind table (rt.bl literal-struct-kind) maps that module to a kind. JS
// answers the same question about its own classes through the same leaves:
// `erlang/is_map` is true for every struct-backed class, and `:__struct__`
// reads the class's module atom. Field layouts are NOT imitated: a field read
// on a struct-backed value is the owning host module's business (contract C2).

import * as R from "./rt.mjs";
import * as Z from "./lazy.mjs";
// `invoke`/`toArray`/metadata/refs/errors are the irreducible HOST ABI; they
// live in abi.mjs, which reaches the general language operations through the
// compiled runtime.
import * as A from "./abi.mjs";
const { EMPTY, Cons, Tup, Kw, HMap, HSet, Vec, Flt, Dec, BLError } = R;

const kw = (s) => R.kw(s);
const T = (...xs) => new Tup(xs);
const L = (a) => R.listFromArray(a);
const arr = (l) => { const a = []; for (let p = l; p instanceof Cons; p = p.t) a.push(p.h); return a; };
const isList = (x) => x === EMPTY || x instanceof Cons;
const bool = (x) => x === true || x === false;
const exactInteger = (x) => typeof x === "bigint" || Number.isSafeInteger(x);

/** An Erlang-shaped raise: an `ArgumentError` / `badarg` the BEAM would give. */
function badarg(what) { const e = new BLError("errors were found at the given arguments: " + what); e.blType = kw("Elixir.ArgumentError"); throw e; }
function badarith() { const e = new BLError("bad argument in arithmetic expression"); e.blType = kw("Elixir.ArithmeticError"); throw e; }

// ─── the tag protocol ────────────────────────────────────────────────────────

const STRUCT = kw("__struct__");
/** The module atom a struct-backed JS value answers for `:__struct__`, or
    undefined for a value that is not a struct (a plain map, a scalar …).
    ONE property read: every struct-backed class carries `blStruct` on its
    PROTOTYPE (set once below, or by the class itself: Regex, Sorted …), so
    the hottest leaf of compiled core (rt.bl's classifier asks it per value)
    is not an instanceof chain. */
export function structTag(x) {
  if (x === null || typeof x !== "object") return undefined;
  const t = x.blStruct;
  return t instanceof Kw ? t : undefined;
}
for (const [cls, mod] of [[Vec, "Vector"], [HSet, "Set"], [Z.LazySeq, "LazySeq"], [Dec, "Decimal"],
                          [R.Atom, "Atom"], [Z.Delay, "Delay"], [Z.SeqCursor, "SeqCursor"]]) {
  Object.defineProperty(cls.prototype, "blStruct", { value: kw("Elixir.BeamLisp." + mod), writable: false });
}
R.bindStructProtocol({ isMap: (x) => isMap(x), mapGet: (k, m, d) => mapGet(k, m, d), hasKey: (k, m) => NATIVE_OPERATIONS["ec.core.collections.map/has-key?/2"](k, m) });
/** `is_map` on the BEAM is true for every struct: a struct IS a map. */
export const isMap = (x) => x instanceof HMap || (x !== null && typeof x === "object" && x.blStruct instanceof Kw);

const MISSING = {};
function mapGet(k, m, dflt) {
  // a plain map is checked FIRST: a struct rt.bl builds BY HAND
  // (`(maps/put :__struct__ :"Elixir.BeamLisp.Reduced" (maps/new))`) is an
  // HMap carrying the key itself, exactly the BEAM's representation
  if (m instanceof HMap) return m.get(k, dflt);
  if (k === STRUCT) { const t = structTag(m); if (t !== undefined) return t; }
  if (k === kw("meta") && m instanceof Cons) return m.meta ?? null;
  if (structTag(m) !== undefined) {
    // a struct-backed value's own fields (contract C2 moves rt.bl off these)
    if (m.blFields && Object.prototype.hasOwnProperty.call(m.blFields, k.fq)) return m.blFields[k.fq];
    // the metadata field a vector/set/lazy seq carries (`:meta` on the BEAM)
    if (k === kw("meta") || k === kw("metadata")) return m.meta ?? null;
    return dflt;
  }
  return badarg("not a map: " + R.printStr(m));
}

// ─── Erlang term arithmetic and comparison (`erlang/+` as a VALUE, not an op) ─

const num = (x) => (x instanceof Flt ? x.v : x);
export const NATIVE_OPERATIONS = {
  "ec.core.numbers/+/2": (a, b) => R.add(a, b),
  "ec.core.numbers/-/1": (a) => R.neg(a),
  "ec.core.numbers/-/2": (a, b) => R.sub(a, b),
  "ec.core.numbers/*/2": (a, b) => R.mul(a, b),
  "ec.core.numbers///2": (a, b) => {
    if (!(exactInteger(a) || a instanceof Flt) || !(exactInteger(b) || b instanceof Flt)) badarith();
    const left = Number(num(a)), right = Number(num(b));
    const quotient = left / right;
    if (!Number.isFinite(left) || !Number.isFinite(right) || !Number.isFinite(quotient)) badarith();
    return R.flt(quotient);
  },
  "ec.core.numbers/quot/2": (a, b) => R.quot(a, b),
  "ec.core.numbers/rem/2": (a, b) => R.rem(a, b),
  "ec.core.numbers/abs/1": (a) => (a instanceof Flt ? R.flt(Math.abs(a.v)) : typeof a === "bigint" ? (a < 0n ? -a : a) : Math.abs(a)),
  // Exact two's-complement complement. An integer operand is a safe Number or
  // a BigInt (rt's integer model); anything else — a Flt, a Dec, a non-integer
  // or unsafe Number, nil, a boolean, a string — is the BEAM's badarg.
  // Complement in BigInt so a 53-bit input keeps every bit (JS `~` coerces a
  // Number to signed 32). R.add folds the result back through the runtime's
  // one safe-range normalize: a fitting BigInt returns as a Number.
  "ec.core.numbers/bit-not/1": (a) => {
    if (!exactInteger(a)) badarg("bnot");
    return R.add(~BigInt(a), 0);
  },
  "ec.core.numbers/shift-left/2": (a, b) => {
    if (!exactInteger(a) || !exactInteger(b)) badarith();
    try { return R.add(BigInt(a) << BigInt(b), 0); }
    catch (error) {
      if (!(error instanceof RangeError)) throw error;
      const limit = new BLError("a system limit has been reached");
      limit.blType = kw("Elixir.SystemLimitError");
      throw limit;
    }
  },
  "ec.core.compare/equivalent?/2": (a, b) => erlEq(a, b),
  "ec.core.compare/not-equivalent?/2": (a, b) => !erlEq(a, b),
  "ec.core.compare/not=/2": (a, b) => !R.exactEq(a, b),
  "ec.core.compare/=/2": (a, b) => R.exactEq(a, b),
  "ec.core.compare/</2": (a, b) => R.termCompare(a, b) < 0,
  "ec.core.compare/>/2": (a, b) => R.termCompare(a, b) > 0,
  "ec.core.compare/<=/2": (a, b) => R.termCompare(a, b) <= 0,
  "ec.core.compare/>=/2": (a, b) => R.termCompare(a, b) >= 0,
  "ec.core.compare/match!/2": (a, b) => { if (!R.keyEq(a, b)) { const e = new BLError("no match of right hand side value " + R.printStr(b)); e.blType = kw("Elixir.MatchError"); throw e; } return b; },
  "ec.core.compare/and/2": (a, b) => { if (!bool(a) || !bool(b)) badarg("and"); return a && b; },
  "ec.core.numbers/max/2": (a, b) => (R.termCompare(a, b) < 0 ? b : a),
  "ec.core.collections.seq/append/2": (a, b) => { const xs = arr(a); let r = b; for (let i = xs.length - 1; i >= 0; i--) r = new Cons(xs[i], r); return r; },

  "ec.core.types/map?/1": isMap,
  "ec.core.collections.map/has-key?/2": (k, m) => (k === STRUCT ? structTag(m) !== undefined || (m instanceof HMap && m.has(k)) : m instanceof HMap ? m.has(k) : mapGet(k, m, MISSING) !== MISSING),
  "ec.core.types/binary?/1": (x) => typeof x === "string",
  "ec.core.types/boolean?/1": bool,
  "ec.core.types/integer?/1": (x) => R.isInt(x),
  "ec.core.types/fn?/1": (x) => typeof x === "function",
  // arity: a compiled JS fn's `length` is its fixed arity; a multi-arity
  // dispatcher (`...args`) answers 0 there, so it also accepts any arity
  "ec.core.types/fn?/2": (x, n) => typeof x === "function" && (x.length === n || x.length === 0),
  "ec.system.process/process?/1": () => false,
  "ec.core.types/port?/1": () => false,
  "ec.system.process/ref?/1": R.isRef,
  "ec.system.process/make-ref/0": R.makeRef,

  "ec.core.collections.tuple/filled/2": (n, x) => new Tup(new Array(n).fill(x)),
  "ec.core.collections.tuple/replace-at-1/3": (i, t, v) => { if (!(t instanceof Tup) || i < 1 || i > t.items.length) badarg("setelement"); const a = t.items.slice(); a[i - 1] = v; return new Tup(a); },
  "ec.data.codec/format-integer/1": (n) => String(n),
  "ec.data.bytes/from-iolist/1": (x) => iolist(x),
  "ec.data.codec/atom-to-string/2": (a) => (a === null ? "nil" : a === true ? "true" : a === false ? "false" : a.fq),
  "ec.data.codec/string-to-atom/2": (s) => (s === "nil" ? null : s === "true" ? true : s === "false" ? false : kw(s)),

  // a call through a VALUE (`apply f args`): a JS fn spreads the list; a
  // keyword/map/set/vector called as a fn is core's `invoke`
  "ec.core.functions/apply/2": (f, args) => (typeof f === "function" ? f(...arr(args)) : A.invoke(f, ...arr(args))),
  "ec.core.functions/apply/3": (m, f, args) => applyMFA(m, f, arr(args)),
  // `fun M:F/A` as a value: resolved against the leaf table and the self-host
  // module table at CALL time (rt's seed captures its own exports this way)
  // The target is resolved on the FIRST call and kept (a seeded core fn — `+`,
  // `map` — is a make_fun capture, called in every loop); not at creation,
  // because rt's seed captures core functions before core has loaded.
  "ec.core.functions/capture/3": (m, f, a) => {
    const k = (m instanceof Kw ? m.fq : String(m)) + "/" + (f instanceof Kw ? f.fq : String(f)) + "/" + a;
    let target = null;
    const g = (...xs) => (target ??= resolveKey(k))(...xs);
    Object.defineProperty(g, "length", { value: a });
    return g;
  },
  "ec.core.conditions/error/1": (reason) => { throw reason instanceof Error ? reason : Object.assign(new BLError(R.printStr(reason)), { data: reason }); },
  "ec.core.conditions/raise/3": (_kind, reason, _stack) => { throw reason; },
};
const erlEq = (a, b) => R.erlEq(a, b);

/** iodata → string: binaries, codepoint ints, nested lists. */
function iolist(x) {
  if (typeof x === "string") return x;
  let s = "";
  const walk = (l) => {
    for (let p = l; p instanceof Cons; p = p.t) {
      const h = p.h;
      if (typeof h === "number") s += String.fromCodePoint(h);
      else if (typeof h === "string") s += h;
      else if (isList(h)) walk(h);
      else badarg("iolist " + R.printStr(h));
    }
  };
  walk(x);
  return s;
}

// `erlang/apply :lists :reverse …` — a call to a host module by atom. Resolved
// against the leaf table at CALL time (the table is complete by then).
let TABLE = null;
export function bindTable(t) { TABLE = t; }
function applyMFA(m, f, args) {
  return applyKey((m instanceof Kw ? m.fq : String(m)) + "/" + (f instanceof Kw ? f.fq : String(f)) + "/" + args.length, args);
}
/** `mod/fun/arity` → a leaf, or a function of a namespace compiled into this
    build (registered by module name: `Elixir.BeamLisp.Ns.Rt/first/1`). */
const MODULES = new Map();
export function registerModule(modName, exports) { MODULES.set(modName, exports); }
function applyKey(k, args) { return resolveKey(k)(...args); }
/** The function `mod/fun/arity` names: a leaf, else a compiled namespace's
    export (a `f__bl_v` name is the variadic clause, `.v`). */
function resolveKey(k) {
  const fn = TABLE && TABLE[k];
  if (fn !== undefined) return fn;
  const g = moduleKey(k);
  if (g !== undefined) return g;
  throw new BLError("no JS implementation for " + k);
}
/** The compiled namespace export `mod/fun/arity` names, or undefined: a
    `f__bl_v` name is the variadic CLAUSE, the dispatcher's `.v`. */
function moduleKey(k) {
  const i = k.lastIndexOf("/"), j = k.lastIndexOf("/", i - 1);
  const mod = k.slice(0, j), fun = k.slice(j + 1, i);
  const ex = MODULES.get(mod);
  if (ex) {
    const v = fun.endsWith("__bl_v");
    const g = ex["d_" + mangle(v ? fun.slice(0, -6) : fun)];
    if (typeof g === "function") return v && typeof g.v === "function" ? g.v : g;
  }
  return undefined;
}
/** `X`'s remote resolution: a COMPILED namespace's export first (a `__bl_v`
    name as its `.v`), then the exact leaf. The one place a runtime remote
    call resolves, so a static build and eval agree. */
export function resolveRemote(k) {
  const g = moduleKey(k);
  if (g !== undefined) return g;
  const fn = TABLE && TABLE[k];
  if (fn !== undefined) return fn;
  throw new BLError("no JS implementation for " + k);
}
/** js.emit's `mangle` (packages/compiler/lib/js/emit.ec), for looking a BEAM function
    name up in a compiled module's exports. Injective, as there: letters and
    digits pass, `-`→`_`, `_`→`$U`, punctuation by name, a leading digit gains
    `$N`, a reserved word `$R`. emit.bl is the authority; tests/js/rt.test.mjs
    pins this copy against names it emitted. */
const RESERVED = new Set("break case catch class const continue debugger default delete do else export extends finally for function if import in instanceof new return super switch this throw try typeof var void while with yield let static enum await implements package protected interface private public null true false arguments eval".split(" "));
const PUNCT = { 45: "_", 95: "$U", 63: "$Q", 33: "$B", 42: "$S", 62: "$G", 60: "$L", 61: "$E", 43: "$P", 47: "$D", 46: "$O", 39: "$T" };
export function mangle(name) {
  let out = "";
  for (const ch of name) {
    const c = ch.codePointAt(0);
    out += (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || (c >= 48 && c <= 57) ? ch : PUNCT[c] ?? "$" + c + "$";
  }
  if (out.length && out.charCodeAt(0) >= 48 && out.charCodeAt(0) <= 57) out = "$N" + out;
  return RESERVED.has(out) ? out + "$R" : out;
}

// ─── lists / maps ────────────────────────────────────────────────────────────

const call1 = (f, x) => (typeof f === "function" ? f(x) : A.invoke(f, x));
const call2 = (f, x, y) => (typeof f === "function" ? f(x, y) : A.invoke(f, x, y));
export const LISTS = {
  "lists/map/2": (f, l) => L(arr(l).map((x) => call1(f, x))),
  "lists/filter/2": (f, l) => L(arr(l).filter((x) => call1(f, x) === true)),
  "lists/flatmap/2": (f, l) => L(arr(l).flatMap((x) => arr(call1(f, x)))),
  "lists/foreach/2": (f, l) => {
    if (l === EMPTY) return kw("ok");
    if (l instanceof Cons) { let p = l; for (; p instanceof Cons; p = p.t) call1(f, p.h); if (p !== EMPTY) badarg("lists/foreach"); return kw("ok"); }
    for (const x of arr(l)) call1(f, x);
    return kw("ok");
  },
  "lists/foldl/3": (f, acc, l) => {
    let a = acc;
    if (l === EMPTY) return a;
    if (l instanceof Cons) { let p = l; for (; p instanceof Cons; p = p.t) a = call2(f, p.h, a); if (p !== EMPTY) badarg("lists/foldl"); return a; }
    for (const x of arr(l)) a = call2(f, x, a);
    return a;
  },
  "lists/foldr/3": (f, acc, l) => { const xs = arr(l); let a = acc; for (let i = xs.length - 1; i >= 0; i--) a = call2(f, xs[i], a); return a; },
  "lists/any/2": (f, l) => {
    if (l === EMPTY) return false;
    if (l instanceof Cons) { let p = l; for (; p instanceof Cons; p = p.t) if (call1(f, p.h) === true) return true; if (p !== EMPTY) badarg("lists/any"); return false; }
    return arr(l).some((x) => call1(f, x) === true);
  },
  "lists/duplicate/2": (n, x) => L(new Array(n).fill(x)),
  "lists/nthtail/2": (n, l) => { let p = l; for (let i = 0; i < n; i++) { if (!(p instanceof Cons)) badarg("nthtail"); p = p.t; } return p; },
  "lists/join/2": (sep, l) => { const xs = arr(l), o = []; xs.forEach((x, i) => { if (i) o.push(sep); o.push(x); }); return L(o); },
  "lists/droplast/1": (l) => { const xs = arr(l); if (!xs.length) badarg("droplast"); return L(xs.slice(0, -1)); },
  "maps/map/2": (f, m) => { let o = R.EMPTY_MAP; for (const [k, v] of m.entries()) o = o.assoc(k, call2(f, k, v)); return o; },
  // an iterator is the remaining entry list; `next` answers {k, v, it'} | :none
  "maps/iterator/1": (m) => T(kw("bl_map_iter"), L(m.entries().map(([k, v]) => T(k, v)))),
  "maps/next/1": (it) => { const l = it.items[1]; if (!(l instanceof Cons)) return kw("none"); return T(l.h.items[0], l.h.items[1], T(kw("bl_map_iter"), l.t)); },
  "Elixir.Map/delete/2": (m, k) => m.dissoc(k),
  "Elixir.Enum/join/2": (l, sep) => arr(l).map((x) => R.strOf(x)).join(sep),
  "Elixir.Enum/to_list/1": (x) => (isList(x) ? x : L(A.toArray(x))),
  "binary/split/2": (s, sep) => { const i = s.indexOf(sep); return i < 0 ? L([s]) : L([s.slice(0, i), s.slice(i + sep.length)]); },
  "maps/get/3": (k, m, d) => mapGet(k, m, d),
  "maps/get/2": (k, m) => { const v = mapGet(k, m, MISSING); if (v === MISSING) { const e = new BLError("key " + R.printStr(k) + " not found"); e.blType = kw("Elixir.KeyError"); throw e; } return v; },
  "ec.core.collections.map/lookup/2": (k, m) => { const v = mapGet(k, m, MISSING); if (v === MISSING) badarg("map_get " + R.printStr(k)); return v; },
};

// ─── Elixir String (graphemes, as the BEAM) ─────────────────────────────────

const SEG = typeof Intl !== "undefined" && Intl.Segmenter ? new Intl.Segmenter(undefined, { granularity: "grapheme" }) : null;
const ASCII_NO_CRLF = /^[\x00-\x7f]*$/;
const asciiUnits = s => ASCII_NO_CRLF.test(s) && !s.includes("\r\n");
// Immutable, bounded by both entry count and retained UTF-16 units. Ordinary
// String calls benefit automatically; edits cannot grow a process-wide cache.
const GRAPHEMES = new Map();
let retainedUnits = 0;
const graphemes = (s) => {
  if (asciiUnits(s)) return [...s];
  const hit = GRAPHEMES.get(s);
  if (hit) { GRAPHEMES.delete(s); GRAPHEMES.set(s, hit); return hit; }
  const result = Object.freeze(SEG ? Array.from(SEG.segment(s), g => g.segment) : [...s]);
  if (s.length <= 8192) {
    while (GRAPHEMES.size >= 256 || retainedUnits + s.length > 131072) {
      const first = GRAPHEMES.keys().next().value;
      retainedUnits -= first.length; GRAPHEMES.delete(first);
    }
    GRAPHEMES.set(s, result); retainedUnits += s.length;
  }
  return result;
};
Z.bindEnumerableCell((x) => {
  const xs = x instanceof HMap ? x.entries().map(([k, v]) => T(k, v))
    : typeof x === "string" ? graphemes(x) : null;
  return xs === null ? x : xs.length === 0 ? null : L(xs);
});
/** Grapheme count. An all-ASCII string other than one holding "\r\n" (one
    grapheme on the BEAM) has one grapheme per code unit — no segmenter. */
const graphemeLength = (s) => (asciiUnits(s) ? s.length : graphemes(s).length);
// Elixir's `String.trim` family strips Unicode whitespace
const WS = "[\\s\\u0085\\u180e]";
export const STRING = {
  "Elixir.String/split/1": (s) => L(s.split(new RegExp(WS + "+")).filter((x) => x !== "")),
  "Elixir.String/split/2": (s, sep) => L(sep === "" ? graphemes(s) : s.split(sep)),
  "Elixir.String/split/3": (s, sep, opts) => {
    let parts = arr(opts).find((o) => o instanceof Tup && o.items[0] === kw("parts"));
    const trim = arr(opts).some((o) => o instanceof Tup && o.items[0] === kw("trim") && o.items[1] === true);
    let xs;
    if (parts) { const n = parts.items[1]; xs = []; let rest = s; while (xs.length < n - 1) { const i = rest.indexOf(sep); if (i < 0) break; xs.push(rest.slice(0, i)); rest = rest.slice(i + sep.length); } xs.push(rest); }
    else xs = s.split(sep);
    return L(trim ? xs.filter((x) => x !== "") : xs);
  },
  "Elixir.String/graphemes/1": (s) => L(graphemes(s)),
  "Elixir.String/next_grapheme/1": (s) => {
    if (s === "") return null;
    const g = asciiUnits(s.slice(0, 2)) ? s[0] : (SEG ? SEG.segment(s)[Symbol.iterator]().next().value.segment : [...s][0]);
    return T(g, s.slice(g.length));
  },
  "Elixir.String/length/1": graphemeLength,
  "Elixir.String/slice/3": (s, start, len) => asciiUnits(s) ? s.slice(start, start + len) : graphemes(s).slice(start, start + len).join(""),
  "Elixir.String/replace/3": (s, pat, rep) => pat instanceof Regex ? repl(pat, s, rep, true) : s.split(pat).join(rep),
  "Elixir.String/valid?/1": (s) => typeof s === "string" && s.isWellFormed(),
  "Elixir.String/trim/1": (s) => s.replace(new RegExp("^" + WS + "+|" + WS + "+$", "g"), ""),
  "Elixir.String/trim_leading/1": (s) => s.replace(new RegExp("^" + WS + "+"), ""),
  "Elixir.String/trim_trailing/1": (s) => s.replace(new RegExp(WS + "+$"), ""),
  "Elixir.String/contains?/2": (s, x) => s.includes(x),
  "Elixir.String/starts_with?/2": (s, x) => s.startsWith(x),
  "Elixir.String/ends_with?/2": (s, x) => s.endsWith(x),
  "Elixir.String/upcase/1": (s) => s.toUpperCase(),
  "Elixir.String/downcase/1": (s) => s.toLowerCase(),
  "Elixir.String/to_atom/1": (s) => kw(s),
};

// ─── Regex: Elixir's %Regex{} (PCRE) as a JS RegExp ──────────────────────────
// The source text is kept (`~r/…/` prints it); matching uses a `u`-flag RegExp.
// PCRE and JS agree on the patterns Clojure code writes (classes, groups,
// anchors, quantifiers); PCRE-only syntax (possessive `++`, `(?<name>…)` is
// shared) raises at compile, named. Answers measured on the BEAM: `run`
// drops TRAILING unmatched groups ((a)(x)?b on "zab" → ("ab" "a")), a
// replacement's `\1` is group 1, `{:global false}` replaces once.
export class Regex {
  constructor(source, options = "") {
    this.source = source; this.blStruct = kw("Elixir.Regex");
    try {
      if (!/^[imsu]*$/.test(options)) throw new Error("unsupported options " + options);
      // PCRE start-of-pattern verbs ((*UTF8), (*UCP) …) only select Unicode
      // matching, which the "u" flag always gives here: drop them.
      source = source.replace(/^(\(\*(?:UTF8?|UCP)\))+/, "");
      // PCRE permits a leading flag declaration in addition to compile options.
      const leading = source.match(/^\(\?([ims]+)\)/);
      const flags = new Set("u" + options + (leading?.[1] ?? ""));
      this.re = new RegExp(leading ? source.slice(leading[0].length) : source, [...flags].join(""));
    }
    catch (e) { const err = new BLError("regex " + JSON.stringify(source) + " is not supported on the JS target: " + e.message); err.blType = kw("Elixir.Regex.CompileError"); throw err; }
  }
  global() { return new RegExp(this.re.source, this.re.flags + "g"); }
}
const trimGroups = (m) => { const a = [...m].map((x) => (x === undefined ? "" : x)); let n = m.length; while (n > 1 && m[n - 1] === undefined) n--; return L(a.slice(0, n)); };
const jsTemplate = (t) => t.replace(/\$/g, "$$$$").replace(/\\(\d)/g, "$$$1");
const reOpts = (o) => new Map(arr(o).map((t) => [t.items[0].fq, t.items[1]]));
const utf8 = new TextEncoder();
function runRegex(r, s, options) {
  if (options.size === 0 || (options.size === 1 && options.get("return") === kw("binary"))) {
    const match = r.re.exec(s);
    return match ? trimGroups(match) : null;
  }
  if (options.size !== 1 || options.get("return") !== kw("index")) {
    throw new BLError("Regex.run received unsupported options on the JS target.");
  }
  const match = new RegExp(r.re.source, r.re.flags + "d").exec(s);
  if (!match) return null;
  const ranges = match.indices;
  let end = ranges.length;
  while (end > 1 && ranges[end - 1] === undefined) end--;
  return L(ranges.slice(0, end).map(range => range === undefined ? T(-1, 0) :
    T(utf8.encode(s.slice(0, range[0])).length, utf8.encode(s.slice(range[0], range[1])).length)));
}
export const REGEX = {
  "Elixir.Regex/compile!/1": (s) => new Regex(s),
  "Elixir.Regex/compile!/2": (s, flags) => new Regex(s, flags),
  "Elixir.Regex/regex?/1": (x) => x instanceof Regex,
  "Elixir.Regex/source/1": (r) => r.source,
  "Elixir.Regex/run/2": (r, s) => { const m = r.re.exec(s); return m ? trimGroups(m) : null; },
  "Elixir.Regex/run/3": (r, s, opts) => runRegex(r, s, reOpts(opts)),
  "Elixir.Regex/scan/2": (r, s) => L([...s.matchAll(r.global())].map(trimGroups)),
  "Elixir.Regex/replace/3": (r, s, rep) => repl(r, s, rep, true),
  "Elixir.Regex/replace/4": (r, s, rep, o) => repl(r, s, rep, reOpts(o).get("global") !== false),
  "Elixir.String/replace/4": (s, pat, rep, o) => {
    const g = reOpts(o).get("global") !== false;
    if (pat instanceof Regex) return repl(pat, s, rep, g);
    return g ? s.split(pat).join(rep) : s.replace(pat, () => rep);
  },
  "Elixir.String/reverse/1": (s) => graphemes(s).slice().reverse().join(""),
  "Elixir.String/to_charlist/1": (s) => L([...s].map((c) => c.codePointAt(0))),
  "Elixir.List/to_string/1": (l) => iolist(l),
  // clojure.core-ext's `macroexpand-1` reaches the compiler by module: a page
  // that carries it (`--with compiler`, as js.eval) links the real one first;
  // otherwise this names the gap instead of failing the whole build
  "Elixir.BeamLisp.Ns.Compiler/macroexpand_1/2": (f, ns) => {
    const g = TABLE && TABLE.__compiler_macroexpand_1;
    if (!g) throw new BLError("macroexpand-1 needs the compiler in this JS build (bl js build … --with compiler)");
    return g(f, ns);
  },
};
function repl(r, s, rep, global) {
  const re = global ? r.global() : r.re;
  if (typeof rep === "function") return s.replace(re, (...m) => R.strOf(call(rep, m[0])));
  return s.replace(re, jsTemplate(rep));
}
// `String.split(s, %Regex{})`: split on a pattern
const splitPlain = STRING["Elixir.String/split/2"];
STRING["Elixir.String/split/2"] = (s, sep) => (sep instanceof Regex ? L(s.split(sep.global())) : splitPlain(s, sep));

// ─── text output: the shared runtime formats values before this leaf ──────

let output = null;
/** Bind an exact-text sink for an embedding, or null for the host default. */
export function bindOutput(write) {
  if (write !== null && typeof write !== "function") badarg("output sink");
  output = write;
}
function writeText(text) {
  if (output) output(text);
  else if (typeof process !== "undefined" && process.stdout?.write) process.stdout.write(text);
  else console.log(text.endsWith("\n") ? text.slice(0, -1) : text);
}
export const IO = {
  "io/put_chars/2": (device, chars) => {
    const text = iolist(chars), name = device?.fq;
    if (name === "standard_error") { if (typeof process !== "undefined" && process.stderr?.write) process.stderr.write(text); else console.error(text); }
    else if (name === "standard_io") writeText(text);
    else badarg("put_chars device");
    return kw("ok");
  },
  "io/format/2": (format, args) => {
    // These are the Unicode text formats shared rt.bl's printer requests.
    // Value formatting remains entirely in BL, not in this output primitive.
    if (format !== "~ts" && format !== "~ts~n")
      throw new BLError("io/format supports ~ts and ~ts~n on the JS target");
    if (!(args instanceof Cons) || args.t !== EMPTY || typeof args.h !== "string") badarg("io/format");
    writeText(args.h + (format === "~ts~n" ? "\n" : ""));
    return kw("ok");
  },
};

// ─── BEAM-only (contract C3): linked, and a named refusal when called ───────

const beamOnly = (k) => () => { throw new BLError(k + " runs on the BEAM only (not part of the JS target)"); };
export const BEAM_ONLY = Object.fromEntries([
  // Native Source-head fast paths are linked in shared rt, but only the BEAM
  // owns persistent-term/atomics custody. Explicit JS calls refuse by name.
  "atomics/get/2",
  // Compiler hooks remain resolvable in shared code. function_exported is
  // false on JS, and explicit use cannot manufacture BEAM custody/metadata.
  "Elixir.BeamLisp.AOT/constructor_metadata_compiling?/0",
  "Elixir.BeamLisp.AOT/constructor_call!/5",
  "Elixir.BeamLisp.AOT/sdk_constructor_binding_reference/2",
  "Elixir.BeamLisp.AOT/sdk_constructor_declaration_kind/2",
  "Elixir.BeamLisp.AOT/sdk_declaration_kind/2",
  "Elixir.BeamLisp.AOT/staged_macro_kind/2",
  "Elixir.BeamLisp.AOT/staged_macro_lookup/2",
  "Elixir.BeamLisp.Env/assert_native_framework_execution!/0",
  // Sealed BEAM procedures and deferred filesystem Source are guarded in
  // compiler.bl. These capabilities remain BEAM-only if called directly.
  "Elixir.BeamLisp.Env/sealed_value/3", "ec.core.functions/function-info/2",
  "Elixir.BeamLisp.Loader/source_content/1", "Elixir.BeamLisp.Loader/with_search_dir/2",
  "Elixir.BeamLisp.Record/declaration_descriptor/4",
  "Elixir.BeamLisp.Record/declaration_descriptor/5",
  "Elixir.BeamLisp.Record/declaration_kind/3",
  // Native contextual units use the BEAM's raw-term/class validator. Keep
  // its shared ANF callers linkable, but never replace that guard with a
  // permissive JS shape check. Ordinary ANF traversal stays portable.
  "Elixir.BeamLisp.CompilerData/check_contextual_unit!/1",
  // Execution-entry fingerprints use deterministic ETF and native hashing.
  // JS has text binaries; it cannot supply an authentic ETF byte stream.
  "ec.data.bytes/term-encode/1", "ec.data.bytes/term-encode/2",
  "ec.system.process/watch/2", "ec.system.process/exit/2",
  "Elixir.Code/ensure_loaded?/1", "crypto/hash/2", "Elixir.Base/encode16/1", "Elixir.Base/encode16/2",
  "Elixir.BeamLisp.Trace/trace/3", "Elixir.BeamLisp.Trace/trace/4", "Elixir.BeamLisp.Trace/untrace/2",
  "Elixir.BeamLisp.Refs/spawn_exec/1", "Elixir.BeamLisp.Refs/spawn_exec/2",
].map((k) => [k, beamOnly(k)]));

export const HOST_LEAVES = { ...NATIVE_OPERATIONS, ...LISTS, ...STRING, ...REGEX, ...IO, ...BEAM_ONLY };
// The helpers portable-leaves.mjs shares (one definition of each).
export { reOpts, badarg, badarith, exactInteger, beamOnly };
// (COLLECTIONS, NUMBERS, REFS_ERRORS are merged in below, where they are defined)

// ─── collections: Vector / Set / Sorted / Transient ──────────────────────────
// rt.bl reaches these by module name; on JS each is the rt.mjs persistent
// structure's own operation. Answers measured on the BEAM (leafprobe2.bl).

/** A sorted collection: entries kept in the LANGUAGE's `compare` order (the
    BEAM projects that order into :gb_trees keys, host/sorted.bl encode_key;
    here the comparator is `compare` itself). Persistent by copy — the sorted
    family is small-and-ordered by use, never a hot mutable index on a page. */
export class Sorted {
  constructor(kind, es, meta) { this.kind = kind; this.es = es; this.meta = meta ?? null; this.blStruct = kw(kind === "map" ? "Elixir.BeamLisp.Sorted.SortedMap" : "Elixir.BeamLisp.Sorted.SortedSet"); }
  find(k) { let lo = 0, hi = this.es.length; while (lo < hi) { const mid = (lo + hi) >> 1; const c = R.compare(this.es[mid][0], k); if (c === 0) return mid; if (c < 0) lo = mid + 1; else hi = mid; } return -(lo + 1); }
  /** an equal key already present keeps its stored form (Clojure's rule,
      host/sorted.bl map_put_key); only the value changes */
  put(k, v) { const i = this.find(k); const es = this.es.slice(); if (i >= 0) es[i] = [this.es[i][0], v]; else es.splice(-(i + 1), 0, [k, v]); return new Sorted(this.kind, es, this.meta); }
  add(x) { return this.find(x) >= 0 ? this : this.put(x, x); }
  del(k) { const i = this.find(k); if (i < 0) return this; const es = this.es.slice(); es.splice(i, 1); return new Sorted(this.kind, es, this.meta); }
}
const SM = (es) => { let s = new Sorted("map", []); for (const e of es) s = s.put(e[0], e[1]); return s; };
const SS = (xs) => { let s = new Sorted("set", []); for (const x of xs) s = s.add(x); return s; };
const pairOf = (t) => (t instanceof Tup ? [t.items[0], t.items[1]] : t instanceof Vec ? [t.nth(0), t.nth(1)] : badarg("sorted entry " + R.printStr(t)));

class Transient { constructor(v) { this.v = v; this.blStruct = kw("Elixir.BeamLisp.Transient"); } }

export const COLLECTIONS = {
  "Elixir.BeamLisp.Vector/conj/2": (v, x) => v.conj(x),
  "Elixir.BeamLisp.Vector/assoc/3": (v, i, x) => v.assocN(i, x),
  "Elixir.BeamLisp.Vector/count/1": (v) => v.cnt,
  "Elixir.BeamLisp.Vector/first/1": (v) => (v.cnt === 0 ? null : v.nth(0)),
  "Elixir.BeamLisp.Vector/nth/2": (v, i) => v.nth(i, null),
  "Elixir.BeamLisp.Set/new/1": (l) => { let s = R.EMPTY_SET; for (const x of A.toArray(l)) s = s.conj(x); return s; },
  "Elixir.BeamLisp.Set/add/2": (s, x) => s.conj(x),
  "Elixir.BeamLisp.Set/del/2": (s, x) => s.disj(x),
  "Elixir.BeamLisp.Set/member?/2": (s, x) => s.has(x),
  "Elixir.BeamLisp.Set/count/1": (s) => s.cnt,
  "Elixir.BeamLisp.Set/get/3": (s, x, d) => s.get(x, d),
  // no exact (unkeyed) set on JS: the compiler only reaches this on the BEAM
  "Elixir.BeamLisp.Set/new_exact/1": (l) => { let s = R.EMPTY_SET; for (const x of A.toArray(l)) s = s.conj(x); return s; },

  "Elixir.BeamLisp.Sorted/map_new/0": () => new Sorted("map", []),
  "Elixir.BeamLisp.Sorted/map_new/1": (l) => SM(A.toArray(l).map(pairOf)),
  "Elixir.BeamLisp.Sorted/map_put/3": (m, k, v) => m.put(k, v),
  "Elixir.BeamLisp.Sorted/map_put_key/4": (m, hk, k, v) => m.put(k, v),
  "Elixir.BeamLisp.Sorted/map_entry/2": (m, k) => { const i = m.find(k); return i >= 0 ? T(...m.es[i]) : null; },
  "Elixir.BeamLisp.Sorted/map_get/3": (m, k, d) => { const i = m.find(k); return i >= 0 ? m.es[i][1] : d; },
  "Elixir.BeamLisp.Sorted/map_has_key?/2": (m, k) => m.find(k) >= 0,
  "Elixir.BeamLisp.Sorted/map_delete/2": (m, k) => m.del(k),
  "Elixir.BeamLisp.Sorted/map_count/1": (m) => m.es.length,
  "Elixir.BeamLisp.Sorted/map_to_list/1": (m) => L(m.es.map(([k, v]) => T(k, v))),
  "Elixir.BeamLisp.Sorted/set_new/0": () => new Sorted("set", []),
  "Elixir.BeamLisp.Sorted/set_new/1": (l) => SS(A.toArray(l)),
  "Elixir.BeamLisp.Sorted/set_add/2": (s, x) => s.add(x),
  "Elixir.BeamLisp.Sorted/set_add_key/3": (s, hk, x) => s.add(x),
  "Elixir.BeamLisp.Sorted/set_get/3": (s, x, d) => { const i = s.find(x); return i >= 0 ? s.es[i][0] : d; },
  "Elixir.BeamLisp.Sorted/set_del/2": (s, x) => s.del(x),
  "Elixir.BeamLisp.Sorted/set_member?/2": (s, x) => s.find(x) >= 0,
  "Elixir.BeamLisp.Sorted/set_count/1": (s) => s.es.length,
  "Elixir.BeamLisp.Sorted/set_to_list/1": (s) => L(s.es.map(([k]) => k)),
  "Elixir.BeamLisp.Sorted/last_entry/1": (m) => (m.es.length ? (m.kind === "map" ? T(...m.es[m.es.length - 1]) : m.es[m.es.length - 1][0]) : null),
  "Elixir.BeamLisp.Sorted/last_key/1": (m) => (m.es.length ? m.es[m.es.length - 1][0] : null),
  // `{:bound v}` | :unbounded on each side; entries in order, as tuples (map) or keys (set)
  "Elixir.BeamLisp.Sorted/subseq_entries/3": (c, lo, hi) => rangeEntries(c, lo, hi, false),
  "Elixir.BeamLisp.Sorted/rsubseq_entries/3": (c, lo, hi) => rangeEntries(c, lo, hi, true),

  "Elixir.BeamLisp.Transient/transient/1": (x) => new Transient(x),
  // `hash-map`'s link row ({0 :hash_map_empty} (2 :hash_map)): rest is a LIST
  "Elixir.BeamLisp.Transient/hash_map_empty/0": () => R.EMPTY_MAP,
  "Elixir.BeamLisp.Transient/hash_map/3": (k, v, rest) => {
    const xs = arr(rest); if (xs.length % 2) badarg("hash-map requires an even number of forms, got " + (xs.length + 2));
    let m = R.EMPTY_MAP.assoc(k, v); for (let i = 0; i < xs.length; i += 2) m = m.assoc(xs[i], xs[i + 1]); return m;
  },
  "Elixir.BeamLisp.Transient/persistent!/1": (t) => t.v,
  "Elixir.BeamLisp.Transient/get/3": (t, k, d) => A.get(t.v, k, d),
};
function rangeEntries(c, lo, hi, rev) {
  const inLo = (k) => !(lo instanceof Tup) || R.compare(k, lo.items[1]) >= 0;
  const inHi = (k) => !(hi instanceof Tup) || R.compare(k, hi.items[1]) <= 0;
  const es = c.es.filter(([k]) => inLo(k) && inHi(k)).map(([k, v]) => T(k, v));
  return L(rev ? es.reverse() : es);
}

// ─── numbers: BeamLisp.Num (the language's arithmetic), Decimal, Float ──────

export const NUMBERS = {
  "Elixir.BeamLisp.Num/add/2": R.add, "Elixir.BeamLisp.Num/sub/2": R.sub,
  "Elixir.BeamLisp.Num/mul/2": R.mul, "Elixir.BeamLisp.Num/div/2": R.div,
  "Elixir.BeamLisp.Num/neg/1": (a) => R.neg(a),
  "Elixir.BeamLisp.Num/lt/2": R.lt, "Elixir.BeamLisp.Num/gt/2": R.gt,
  "Elixir.BeamLisp.Num/le/2": R.le, "Elixir.BeamLisp.Num/ge/2": R.ge,
  "Elixir.BeamLisp.Num/num_eq/2": R.numEq,
  "Elixir.BeamLisp.Decimal/new/1": R.decimalOf,
  "Elixir.BeamLisp.Decimal/of/2": R.decimalScaled,
  "Elixir.BeamLisp.Decimal/parse!/1": R.decimalParse,
  "Elixir.BeamLisp.Decimal/from_float/1": R.decimalFromFloat,
  "Elixir.BeamLisp.Decimal/zero/0": () => R.dec(0n, 0),
  "Elixir.BeamLisp.Decimal/one/0": () => R.dec(1n, 0),
  "Elixir.BeamLisp.Decimal/ten/0": () => R.dec(10n, 0),
  "Elixir.BeamLisp.Decimal/add/2": R.decimalAdd,
  "Elixir.BeamLisp.Decimal/sub/2": R.decimalSubtract,
  "Elixir.BeamLisp.Decimal/mul/2": R.decimalMultiply,
  "Elixir.BeamLisp.Decimal/neg/1": R.decimalNegate,
  "Elixir.BeamLisp.Decimal/abs/1": R.decimalAbs,
  "Elixir.BeamLisp.Decimal/signum/1": R.decimalSign,
  "Elixir.BeamLisp.Decimal/compare/2": R.decimalCompare,
  "Elixir.BeamLisp.Decimal/div/2": (a, b) => R.decimalDivide(a, b),
  "Elixir.BeamLisp.Decimal/div/4": R.decimalDivide,
  "Elixir.BeamLisp.Decimal/rescale/2": (d, scale) => R.decimalRescale(d, scale),
  "Elixir.BeamLisp.Decimal/rescale/3": (d, scale, mode) => R.decimalRescale(d, scale, mode),
  "Elixir.BeamLisp.Decimal/strip_zeros/1": R.decimalStrip,
  "Elixir.BeamLisp.Decimal/move_point_left/2": (d, n) => R.decimalMove(d, n, true),
  "Elixir.BeamLisp.Decimal/move_point_right/2": (d, n) => R.decimalMove(d, n, false),
  "Elixir.BeamLisp.Decimal/precision/1": R.decimalPrecision,
  "Elixir.BeamLisp.Decimal/to_integer/1": R.decimalIntegerPart,
  "Elixir.BeamLisp.Decimal/to_float/1": R.decimalFloat,
  "Elixir.Float/to_string/1": R.shortestFloatText,
  "Elixir.BeamLisp.Decimal/to_literal/1": (d) => d.plain() + "M",
  "Elixir.BeamLisp.Decimal/to_plain_string/1": (d) => d.plain(),
  // the exact {numerator, denominator} of a float (IEEE-754 is dyadic)
  "Elixir.Float/ratio/1": (f) => {
    let v = f instanceof Flt ? f.v : f; if (v === 0) return T(0, 1);
    let den = 1n; while (!Number.isInteger(v)) { v *= 2; den *= 2n; }
    let numr = BigInt(v); const g = (a, b) => (b === 0n ? (a < 0n ? -a : a) : g(b, a % b)); const d = g(numr, den);
    const n = (x) => (x >= BigInt(Number.MIN_SAFE_INTEGER) && x <= BigInt(Number.MAX_SAFE_INTEGER) ? Number(x) : x);
    return T(n(numr / d), n(den / d));
  },
};

// ─── refs and errors: Refs / ExInfo / Exception / Record / Multi ────────────

class Volatile { constructor(v) { this.v = v; this.blStruct = kw("Elixir.BeamLisp.Volatile"); } }
function refsDeref(a) {
  if (a instanceof HMap && a.get(STRUCT, null) === kw("Elixir.BeamLisp.Reduced")) return a.get(kw("value"), null);
  if (a instanceof Volatile) return a.v;
  return A.deref(a);
}
const exMessage = (e) => (e instanceof Error ? e.message : R.printStr(e));
export const REFS_ERRORS = {
  "Elixir.BeamLisp.Refs/atom/1": (v) => A.atom(v),
  // Refs.deref reads EVERY derefable (refs.bl deref/1): atoms and volatiles
  // (`.v`), delays (forced), and the `Reduced` sentinel — a map rt.bl builds
  // by hand, `{:__struct__ Reduced, :value v}` — whose payload is `:value`
  "Elixir.BeamLisp.Refs/deref/1": (a) => refsDeref(a),
  "Elixir.BeamLisp.Refs/deref/3": (a) => refsDeref(a),
  "Elixir.BeamLisp.Refs/swap!/2": (a, f) => A.swap_BANG(a, f),
  // BEAM ABI: the extra args arrive as ONE list (Refs.swap!(a, f, args))
  "Elixir.BeamLisp.Refs/swap!/3": (a, f, rest) => A.swap_BANG(a, f, ...arr(rest)),
  "Elixir.BeamLisp.Refs/reset!/2": (a, v) => A.reset_BANG(a, v),
  "Elixir.BeamLisp.Refs/vswap!/2": (v, f) => { v.v = call(f, v.v); return v.v; },
  "Elixir.BeamLisp.Refs/vswap!/3": (v, f, rest) => { v.v = call(f, v.v, ...arr(rest)); return v.v; },
  "Elixir.BeamLisp.Refs/volatile?/1": (x) => x instanceof Volatile,
  "Elixir.BeamLisp.Refs/volatile/1": (v) => new Volatile(v),
  "Elixir.BeamLisp.Refs/vreset!/2": (v, x) => { v.v = x; return x; },
  "Elixir.BeamLisp.ExInfo/ex_info/2": (m, d) => A.ex_info(m, d),
  "Elixir.BeamLisp.ExInfo/ex_message/1": (e) => exMessage(e),
  "Elixir.BeamLisp.ExInfo/ex_data/1": (e) => (e instanceof Error ? e.data ?? null : null),
  "Elixir.BeamLisp.ExInfo/ex_original/1": (e) => (e instanceof Error && e.blOriginal !== undefined ? e.blOriginal : e),
  // `(throw x)`: an Error is thrown as is; any other payload becomes an
  // ex-info whose message is its printed form and whose data is the payload
  // when it is a map (BEAM: (throw {:k 1}) → ["{:k 1}" {:k 1}]; "str" → ["\"str\"" nil])
  "Elixir.BeamLisp.ExInfo/raise_payload/1": (x) => { if (x instanceof Error) throw x; const e = new BLError(R.printStr(x), x instanceof HMap ? x : null); e.blOriginal = x; throw e; },
  "Elixir.Exception/normalize/3": (_kind, v) => A.exception_normalize(_kind, v, null),
  "Elixir.ArgumentError/exception/1": (msg) => { const e = new BLError(typeof msg === "string" ? msg : R.printStr(msg)); e.blType = kw("Elixir.ArgumentError"); return e; },
  "Elixir.FunctionClauseError/exception/1": (opts) => {
    const o = new Map(arr(opts).map((t) => [t.items[0].fq, t.items[1]]));
    const mod = o.get("module"), m = mod instanceof Kw ? (mod.fq.startsWith("Elixir.") ? mod.fq.slice(7) : ":" + mod.fq) : String(mod);
    const e = new BLError("no function clause matching in " + m + "." + atomText(o.get("function")) + "/" + o.get("arity"));
    e.blType = kw("Elixir.FunctionClauseError"); return e;
  },
  "Elixir.BeamLisp.Record/record?/1": () => false,
  "Elixir.BeamLisp.Record/info/1": () => null,
  "Elixir.BeamLisp.Record/fields_of/1": () => EMPTY,
  "Elixir.BeamLisp.Multi/type_of/1": (x) => A.type(x),
  "Elixir.BeamLisp.Env/match/1": () => EMPTY,
  // `read-string`: the compiler namespace's reader-to-data, when this page
  // carries the compiler (a js.eval build registers `compiler/read_data`);
  // a page without one cannot read source
  "Elixir.BeamLisp.Compiler/read_data/1": (src) => {
    const f = TABLE && TABLE["Elixir.BeamLisp.Ns.Compiler/read_data/1"];
    if (!f) throw new BLError("read-string needs the compiler in this JS build (bl js build js.eval …)");
    return f(src);
  },
  "Elixir.Kernel/inspect/1": (x) => inspect(x),
  "Elixir.Kernel/inspect/2": (x) => inspect(x),
};
const atomText = (a) => (a instanceof Kw ? a.fq : String(a));

/** Elixir `inspect` of the terms the runtime's error messages carry (BEAM,
    measured): "s" → "\"s\"", :k → ":k", nil → "nil", (1 :a) → "[1, :a]",
    {1, "x"} → "{1, \"x\"}", {:a 1} → "%{a: 1}", :"Elixir.Foo" → "Foo". */
export function inspect(x) {
  if (x === null || x === undefined) return "nil";
  if (x === true || x === false) return String(x);
  if (typeof x === "string") return JSON.stringify(x);
  if (typeof x === "number" || typeof x === "bigint") return String(x);
  if (x instanceof Flt) return R.printStr(x);
  if (x instanceof Kw) return x.fq.startsWith("Elixir.") ? x.fq.slice(7) : ":" + x.fq;
  if (x === EMPTY || x instanceof Cons) return "[" + arr(x).map(inspect).join(", ") + "]";
  if (x instanceof Tup) return "{" + x.items.map(inspect).join(", ") + "}";
  if (x instanceof HMap) return "%{" + x.entries().map(([k, v]) => (k instanceof Kw ? k.fq + ": " : inspect(k) + " => ") + inspect(v)).join(", ") + "}";
  return R.printStr(x);
}

Object.assign(HOST_LEAVES, COLLECTIONS, NUMBERS, REFS_ERRORS);
