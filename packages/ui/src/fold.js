// ui/fold.js — the page host for ui.behavior.interaction.
//
// Two halves in one file, and no dependency:
//
//   core   the same folds as ui/behavior/interaction.bl, over the same closed vocabulary
//          ([["cursor"],["marks"],["typeahead"]] …). A part carries its
//          behavior as DATA in data-fold; no code crosses the wire. `sweep`
//          and `script` print what ui.behavior.interaction prints, and
//          tests/bl/ui/fold_host_test.bl refuses a host that differs.
//
//   bind   the DOM side. It reads state FROM the page's witnesses (the
//          element with data-cursor, aria-selected, data-open) and writes
//          only ephemeral facts back: the cursor, an open layer, a drag in
//          progress. So it holds no state a server patch can invalidate.
//          What is chosen is not decided here: choosing CLICKS the item, and
//          the item's own event term travels through whatever relays clicks
//          (live's client). A committed range value is the native input's
//          `change`, relayed the same way.
//
// Works as a classic <script> (binds itself) and under Node (core only).
(function (global) {
  "use strict";

  // ── core ─────────────────────────────────────────────────────────────
  const clamp = (lo, hi, x) => Math.max(lo, Math.min(hi, x));
  const quot = (a, b) => Math.trunc(a / b);
  const THRESHOLD = 3;

  const cursorMove = (items, at, dir) => {
    const n = items.length, i = items.indexOf(at);
    if (n === 0) return null;
    if (dir === "first") return items[0];
    if (dir === "last") return items[n - 1];
    if (i < 0) return items[0];
    return dir === "next" ? items[(i + 1) % n] : items[(i + n - 1) % n];
  };

  const prefixHit = (labels, typed) => labels.findIndex((l) => String(l).toLowerCase().startsWith(typed));

  const locate = (space, geom, p) => {
    const { lo, hi, step } = space, len = geom.length;
    const t = clamp(0, len, p - geom.start);
    if (space.kind === "slots") return clamp(lo, hi, quot(t * (hi + 1), len));
    const raw = quot(t * (hi - lo), len);
    return clamp(lo, hi, lo + step * quot(raw + quot(step, 2), step));
  };

  const nudge = (space, v, k) => {
    const { lo, hi, step } = space;
    if (k === "ArrowRight" || k === "ArrowUp") return Math.min(hi, v + step);
    if (k === "ArrowLeft" || k === "ArrowDown") return Math.max(lo, v - step);
    return k === "Home" ? lo : k === "End" ? hi : v;
  };

  const settle = (s, v) => {
    const rest = { ...s, draft: null, origin: null, phase: "idle" };
    return v === s.value ? rest : { ...rest, value: v, out: [...s.out, ["commit", v]] };
  };

  const V_KEYS = { ArrowDown: ["move", "next"], ArrowUp: ["move", "prev"], Home: ["move", "first"], End: ["move", "last"] };
  const H_KEYS = { ArrowRight: ["move", "next"], ArrowLeft: ["move", "prev"], Home: ["move", "first"], End: ["move", "last"] };

  const folds = {
    cursor: (axis) => ({
      state: { at: null },
      keys: axis === "horizontal" ? H_KEYS : V_KEYS,
      step: (s, items, [op, arg]) => (op === "move" ? { ...s, at: cursorMove(items, s.at, arg) } : s),
    }),
    marks: (mode = "one") => ({
      state: { marked: [], out: [] },
      keys: { Enter: ["mark"], " ": ["mark"] },
      step: (s, _items, [op]) => {
        const at = s.at;
        if (op === "mark" && at != null) {
          const has = s.marked.includes(at);
          if (mode === "many") {
            const next = has ? s.marked.filter((x) => x !== at) : [...s.marked, at];
            return { ...s, marked: next, out: [...s.out, ["commit", at]] };
          }
          return has && s.marked.length === 1 ? s : { ...s, marked: [at], out: [...s.out, ["commit", at]] };
        }
        if (op === "move" && mode === "follow" && at != null && !s.marked.includes(at))
          return { ...s, marked: [at], out: [...s.out, ["commit", at]] };
        return s;
      },
    }),
    typeahead: () => ({
      state: { typed: "" },
      keys: {},
      step: (s, items, [op, arg]) => {
        if (op === "type") {
          const typed = s.typed + String(arg).toLowerCase();
          const i = prefixHit(items, typed);
          return { ...s, typed, at: i < 0 ? s.at : items[i] };
        }
        return op === "move" ? { ...s, typed: "" } : s;
      },
    }),
    layer: () => ({
      state: { open: false },
      keys: { Escape: ["close"] },
      step: (s, _items, [op]) =>
        op === "open" ? { ...s, open: true }
        : op === "close" ? { ...s, open: false }
        : op === "toggle" ? { ...s, open: !s.open }
        : op === "mark" && s.open ? { ...s, open: false }
        : s,
    }),
    drag: (space, value, geom = { start: 0, length: 100 }) => ({
      state: { value: value ?? space.lo, draft: null, origin: null, phase: "idle", out: [] },
      keys: {
        Escape: ["cancel"],
        ArrowRight: ["nudge", "ArrowRight"], ArrowLeft: ["nudge", "ArrowLeft"],
        ArrowUp: ["nudge", "ArrowUp"], ArrowDown: ["nudge", "ArrowDown"],
        Home: ["nudge", "Home"], End: ["nudge", "End"],
      },
      step: (s, _items, [op, arg]) => {
        const phase = s.phase;
        if (op === "down") return phase === "idle" ? { ...s, phase: "pressed", origin: arg } : s;
        if (op === "move") {
          if (phase === "pressed" && Math.abs(arg - s.origin) >= THRESHOLD)
            return { ...s, phase: "dragging", draft: locate(space, geom, arg) };
          return phase === "dragging" ? { ...s, draft: locate(space, geom, arg) } : s;
        }
        if (op === "up") {
          if (phase === "dragging") return settle(s, s.draft);
          if (phase === "pressed")
            return space.kind === "track" ? settle(s, locate(space, geom, s.origin)) : { ...s, origin: null, phase: "idle" };
          return s;
        }
        if (op === "cancel") return { ...s, draft: null, origin: null, phase: "idle" };
        if (op === "nudge") return phase === "idle" ? settle(s, nudge(space, s.value, arg)) : s;
        return s;
      },
    }),
  };

  // A spec is data: [[head, arg…] …]. `make` is its only reader.
  const make = (spec, geom) => {
    const parts = spec.map((e) => {
      if (!folds[e[0]]) throw new Error("ui.behavior.interaction: " + JSON.stringify(e) + " is not a fold");
      return e[0] === "drag" ? folds.drag(e[1], e[2], geom) : folds[e[0]](e[1]);
    });
    return {
      state: Object.assign({}, ...parts.map((p) => p.state)),
      keys: Object.assign({}, ...parts.map((p) => p.keys).reverse()),
      step: (s, items, term) => parts.reduce((acc, p) => p.step(acc, items, term), s),
    };
  };

  const termFor = (fold, g) => (Array.isArray(g) ? g : fold.keys[g] ?? (g.length === 1 ? ["type", g] : null));
  const step = (fold, items, s, g) => { const t = termFor(fold, g); return t ? fold.step(s, items, t) : s; };
  const play = (fold, items, gestures) => gestures.reduce((s, g) => step(fold, items, s, g), fold.state);

  const moveItem = (xs, from, to) => {
    const without = [...xs.slice(0, from), ...xs.slice(from + 1)];
    return [...without.slice(0, to), xs[from], ...without.slice(to)];
  };

  // ── the checks every host must agree on (see ui.behavior.interaction/sweep, /script) ──
  const TRACK = { kind: "track", lo: 0, hi: 100, step: 5 };
  const sweepSlider = () => make([["drag", TRACK, 20]], { start: 20, length: 200 });
  const ALPHABET = [["down", 30], ["down", 150], ["move", 31], ["move", 90], ["move", 400], ["up"], ["cancel"],
                    ["nudge", "ArrowRight"], ["nudge", "Home"]];
  const traceCode = (s) =>
    s.value + 7 * s.out.length + 3 * (s.phase === "idle" ? 0 : s.phase === "pressed" ? 1 : 2) + (s.draft ?? 0);

  const sweep = (maxLen) => {
    const slider = sweepSlider();
    let acc = 0, seen = 0;
    for (let len = 0; len <= maxLen; len++) {
      const total = 9 ** len;
      for (let n = 0; n < total; n++) {
        const ds = []; let m = n;
        for (let i = 0; i < len; i++) { ds.unshift(m % 9); m = quot(m, 9); }
        acc = (acc * 31 + traceCode(play(slider, null, ds.map((d) => ALPHABET[d])))) % 1000003;
        seen++;
      }
    }
    return [seen, acc];
  };

  const PEOPLE = ["Ada Lovelace", "Grace Hopper", "Katherine Johnson", "Margaret Hamilton"];
  const script = () => {
    const l = play(make([["cursor"], ["marks"], ["typeahead"]]), PEOPLE, ["ArrowDown", "ArrowDown", "k", "Enter", "ArrowDown"]);
    const s = play(sweepSlider(), null, [["down", 60], ["move", 61], ["move", 149], ["up"], "ArrowRight", ["down", 30], ["move", 200], "Escape"]);
    const r = play(make([["drag", { kind: "slots", lo: 0, hi: 4, step: 1 }, 1]], { start: 0, length: 200 }), null, [["down", 50], ["move", 170], ["up"]]);
    const t = play(make([["cursor", "horizontal"], ["marks", "follow"]]), ["a", "b", "c"], ["ArrowRight", "ArrowRight", "ArrowLeft"]);
    return [l.at, l.marked[0], l.typed, s.value, s.out.length, s.phase, r.value, moveItem(["a", "b", "c", "d", "e"], 1, r.value),
            t.at, t.marked[0], t.out.length];
  };

  // Printed the way Enchant prints: strings quoted, vectors in brackets.
  const pr = (v) => (Array.isArray(v) ? "[" + v.map(pr).join(" ") + "]" : typeof v === "string" ? JSON.stringify(v) : v == null ? "nil" : String(v));

  const core = { cursorMove, prefixHit, locate, nudge, make, termFor, step, play, moveItem, sweep, script, pr, vocabulary: Object.keys(folds) };

  // ── bind ─────────────────────────────────────────────────────────────
  function bind(doc) {
    const typed = new WeakMap(); // root → {text, at}
    let ids = 0;

    const specOf = (root) => { try { return JSON.parse(root.getAttribute("data-fold")) || []; } catch (_e) { return []; } };
    const has = (spec, head) => spec.find((e) => e[0] === head);
    const rootOf = (el) => (el && el.closest ? el.closest("[data-fold]") : null);
    const itemsOf = (root) =>
      [...root.querySelectorAll("[data-item]")].filter(
        (el) => el.closest("[data-fold]") === root && el.getAttribute("aria-disabled") !== "true" &&
                !el.hidden && !el.closest("[hidden]"));

    // state is read from the witnesses, never remembered
    const cursorOf = (els) => {
      let i = els.findIndex((el) => el.hasAttribute("data-cursor"));
      if (i < 0) i = els.findIndex((el) => el.getAttribute("aria-selected") === "true");
      return i;
    };
    const isOpen = (root) => root.hasAttribute("data-open");

    const setCursor = (root, els, i) => {
      els.forEach((el, j) => (j === i ? el.setAttribute("data-cursor", "") : el.removeAttribute("data-cursor")));
      const el = els[i];
      if (!el) return;
      if (!el.id) el.id = "loom-item-" + ++ids;
      (root.querySelector("[data-trigger]") || root).setAttribute("aria-activedescendant", el.id);
      if (el.scrollIntoView) el.scrollIntoView({ block: "nearest", inline: "nearest" });
    };

    const setOpen = (root, open) => {
      if (open) root.setAttribute("data-open", ""); else root.removeAttribute("data-open");
      const trigger = root.querySelector("[data-trigger]");
      if (trigger) trigger.setAttribute("aria-expanded", open ? "true" : "false");
      if (open) { const els = itemsOf(root); setCursor(root, els, Math.max(0, cursorOf(els))); }
    };

    const closeOthers = (keep) =>
      doc.querySelectorAll("[data-fold][data-open]").forEach((r) => { if (r !== keep) setOpen(r, false); });

    doc.addEventListener("keydown", (e) => {
      const root = rootOf(e.target);
      if (!root || e.defaultPrevented || e.ctrlKey || e.metaKey || e.altKey) return;
      const spec = specOf(root);
      const cursor = has(spec, "cursor");
      if (!cursor) return;
      const layer = has(spec, "layer"), marks = has(spec, "marks");
      const els = itemsOf(root);
      const idx = els.map((_el, i) => i);
      const at = cursorOf(els);
      const keys = cursor[1] === "horizontal" ? H_KEYS : V_KEYS;
      // in a text field, Space, Home, End and letters belong to the field
      const inField = e.target.matches && e.target.matches("input:not([type=range]):not([type=hidden]),textarea");
      if (inField && (e.key === " " || e.key === "Home" || e.key === "End")) return;
      if (inField && e.key === "Backspace" && e.target.value === "") {
        const chips = [...root.querySelectorAll("[data-remove]")];
        if (chips.length) { e.preventDefault(); chips[chips.length - 1].click(); return; }
        // in a palette with steps, an empty filter's Backspace is a step back
        const back = root.querySelector("[data-back]");
        if (back) { e.preventDefault(); back.click(); }
        return;
      }

      if (layer && !isOpen(root)) {
        if (e.key === "ArrowDown" || e.key === "ArrowUp") { e.preventDefault(); closeOthers(root); setOpen(root, true); }
        return; // Enter and Space are the trigger's own click
      }
      if (layer && (e.key === "Escape" || e.key === "Tab")) {
        if (e.key === "Escape") e.preventDefault();
        setOpen(root, false);
        return;
      }
      if (cursor[1] === "grid") {
        // a month: a step is a day, a row is a week; Page keys turn the month
        const cols = Number(cursor[2] || 7);
        if (e.key === "PageUp" || e.key === "PageDown") {
          const b = root.querySelector(e.key === "PageUp" ? "[data-page=prev]" : "[data-page=next]");
          if (b) { e.preventDefault(); b.click(); }
          return;
        }
        const dow = at < 0 ? 0 : Number(els[at].getAttribute("data-dow") || 0);
        const by = { ArrowRight: 1, ArrowLeft: -1, ArrowDown: cols, ArrowUp: -cols, Home: -dow, End: cols - 1 - dow }[e.key];
        if (by != null) {
          e.preventDefault();
          const next = Math.max(0, Math.min(els.length - 1, (at < 0 ? 0 : at) + by));
          setCursor(root, els, next);
          if (els[next].focus && root.contains(doc.activeElement)) els[next].focus();
          return;
        }
      }
      const move = keys[e.key];
      if (move) {
        e.preventDefault();
        const next = cursorMove(idx, at < 0 ? null : at, move[1]);
        if (next == null) return;
        typed.delete(root);
        setCursor(root, els, next);
        if (marks && marks[1] === "follow" && els[next].getAttribute("aria-selected") !== "true") els[next].click();
        return;
      }
      if (e.key === "Enter" || e.key === " ") {
        if (at < 0) return;
        e.preventDefault();
        els[at].click(); // the item's own term is what gets relayed
        return;
      }
      if (has(spec, "typeahead") && e.key.length === 1) {
        const prev = typed.get(root);
        const text = (prev && Date.now() - prev.at < 700 ? prev.text : "") + e.key.toLowerCase();
        typed.set(root, { text, at: Date.now() });
        const hit = prefixHit(els.map((el) => el.textContent.trim()), text);
        if (hit >= 0) { e.preventDefault(); setCursor(root, els, hit); }
      }
    });

    doc.addEventListener("click", (e) => {
      const trigger = e.target.closest && e.target.closest("[data-trigger]");
      const root = rootOf(e.target);
      if (trigger && root) { closeOthers(root); setOpen(root, !isOpen(root)); return; }
      const item = e.target.closest && e.target.closest("[data-item]");
      if (item && root) {
        const els = itemsOf(root);
        setCursor(root, els, els.indexOf(item));
        if (has(specOf(root), "layer") && !root.hasAttribute("data-keep-open")) {
          setOpen(root, false);
          const t = root.querySelector("[data-trigger]");
          if (t && t.focus) t.focus();
        } else if (root.hasAttribute("data-keep-open")) {
          const f = root.querySelector("input[data-filter]");
          if (f) { f.value = ""; applyFilter(root, ""); f.focus(); }
        }
        return;
      }
      closeOthers(root && isOpen(root) ? root : null); // a click anywhere else dismisses what is open
    });

    // a native range input is the drag; mirror it into facts while it moves
    const rangeOf = (t) => (t && t.matches && t.matches("input[type=range]") ? rootOf(t) : null);
    const mirror = (root, input) => {
      const lo = Number(input.min || 0), hi = Number(input.max || 100), v = Number(input.value);
      root.style.setProperty("--pct", String(hi === lo ? 0 : Math.round((100 * (v - lo)) / (hi - lo))));
      root.setAttribute("data-value", String(v));
    };
    doc.addEventListener("input", (e) => { const root = rangeOf(e.target); if (root) mirror(root, e.target); });
    doc.addEventListener("pointerdown", (e) => { const root = rangeOf(e.target); if (root) root.setAttribute("data-dragging", ""); });
    const release = () => doc.querySelectorAll("[data-fold][data-dragging]").forEach((r) => r.removeAttribute("data-dragging"));
    doc.addEventListener("pointerup", release);
    doc.addEventListener("pointercancel", release);

    // ════════════════════════════════════════════════════════════════════
    // Behaviors only a page can run: they read where a pointer is over which
    // box, and the text of what is shown. Each one's RESULT leaves the page
    // the way every choice does, as the term a part declared: either the
    // item's own click, or a value put on the part's hidden
    // input[data-commit], whose data-ev-change term carries it.
    // ════════════════════════════════════════════════════════════════════

    // what a screen reader hears; outside the live root, so no patch removes it
    let sayEl = null;
    const say = (text) => {
      if (!sayEl) {
        sayEl = doc.createElement("div");
        sayEl.setAttribute("aria-live", "assertive");
        sayEl.setAttribute("data-loom-say", "");
        Object.assign(sayEl.style, { position: "fixed", width: "1px", height: "1px", overflow: "hidden",
                                     clip: "rect(0 0 0 0)", whiteSpace: "nowrap", left: "0", top: "0" });
        doc.body.appendChild(sayEl);
      }
      sayEl.textContent = "";
      setTimeout(() => { sayEl.textContent = text; }, 30);
    };

    const commit = (scope, value) => {
      const input = scope.querySelector("input[data-commit]");
      if (!input) return false;
      input.value = value;
      input.dispatchEvent(new Event("change", { bubbles: true }));
      return true;
    };
    const labelOf = (el) => ((el.querySelector("[data-label]") || el).textContent || "").trim();

    // ── filter: a field narrows the items to those it matches ───────────
    // Letters in order, anywhere ("rpt" finds "Report"). Matching letters are
    // highlighted with the CSS Highlight API, which leaves the DOM alone.
    const fuzzy = (text, q) => {
      const t = text.toLowerCase(); let i = 0; const at = [];
      for (const ch of q) { const j = t.indexOf(ch, i); if (j < 0) return null; at.push(j); i = j + 1; }
      return at;
    };
    const highlight = (ranges) => {
      if (!(globalThis.CSS && CSS.highlights && globalThis.Highlight)) return;
      const rs = [];
      ranges.forEach(([el, at]) => {
        const walker = doc.createTreeWalker(el, 4 /* text */);
        let node, offset = 0, k = 0;
        while ((node = walker.nextNode()) && k < at.length) {
          const len = node.textContent.length;
          while (k < at.length && at[k] < offset + len) {
            const r = new Range(); r.setStart(node, at[k] - offset); r.setEnd(node, at[k] - offset + 1); rs.push(r); k++;
          }
          offset += len;
        }
      });
      CSS.highlights.set("loom-match", new Highlight(...rs));
    };
    const applyFilter = (root, raw) => {
      const q = String(raw || "").trim().toLowerCase().replace(/\s+/g, "");
      const items = [...root.querySelectorAll("[data-item]")].filter((el) => el.closest("[data-fold]") === root);
      let shown = 0; const ranges = [];
      items.forEach((el) => {
        if (el.hasAttribute("data-pinned")) { el.hidden = false; return; }
        const label = el.querySelector("[data-label]") || el;
        const at = q ? fuzzy(label.textContent, q) : [];
        el.hidden = at === null;
        if (at) { shown++; if (q) ranges.push([label, at]); }
      });
      root.querySelectorAll("[data-group]").forEach((g) => {
        g.hidden = ![...g.querySelectorAll("[data-item]")].some((el) => !el.hidden);
      });
      const none = root.querySelector("[data-none]"); if (none) none.hidden = shown > 0;
      const count = root.querySelector("[data-count]");
      if (count) count.textContent = q ? shown + (shown === 1 ? " match" : " matches") : "";
      highlight(ranges);
      items.forEach((el) => el.removeAttribute("data-cursor"));
      const els = itemsOf(root);
      if (els.length) setCursor(root, els, 0);
    };
    doc.addEventListener("input", (e) => {
      const t = e.target;
      if (!(t && t.matches && t.matches("input[data-filter]"))) return;
      const root = rootOf(t); if (!root) return;
      if (has(specOf(root), "layer") && !isOpen(root)) { closeOthers(root); setOpen(root, true); }
      applyFilter(root, t.value);
    });
    // A WORD NOT THERE YET: in a token field that takes new words
    // (input[data-commit][data-new]), Enter on a filter that matches nothing
    // commits "+word". The field says what it adds, never the whole set, so
    // two people tagging at once both land.
    doc.addEventListener("keydown", (e) => {
      const t = e.target;
      if (e.key !== "Enter" || !(t && t.matches && t.matches("input[data-filter]"))) return;
      const root = rootOf(t);
      if (!root || !root.querySelector("input[data-commit][data-new]")) return;
      const word = t.value.trim();
      if (!word || itemsOf(root).length) return;
      e.preventDefault(); e.stopPropagation();
      commit(root, "+" + word);
      t.value = ""; applyFilter(root, "");
    }, true);

    // ── dialog: a modal surface on the platform's own <dialog> ───────────
    const openDialog = (dlg) => {
      if (!dlg || dlg.open || !dlg.showModal) return;
      dlg.showModal();
      const f = dlg.querySelector("input[data-filter]");
      if (f) { f.value = ""; applyFilter(rootOf(f) || dlg, ""); f.focus(); }
    };
    doc.addEventListener("click", (e) => {
      const opener = e.target.closest && e.target.closest("[data-opens]");
      if (opener) { e.preventDefault(); openDialog(doc.getElementById(opener.getAttribute("data-opens"))); return; }
      const dlg = e.target.closest && e.target.closest("dialog[open]");
      if (!dlg) return;
      if (e.target === dlg) {
        // a press on the backdrop, outside the surface, dismisses
        const r = dlg.getBoundingClientRect();
        if (e.clientX < r.left || e.clientX > r.right || e.clientY < r.top || e.clientY > r.bottom) {
          if (dlg.hasAttribute("data-mounted-modal")) dlg.querySelector("[data-dismiss]")?.click();
          else dlg.close();
        }
        return;
      }
      if (dlg.hasAttribute("data-mounted-modal") || e.target.closest("[data-step],[data-back]")) return; // a step leads on, inside the dialog
      if (e.target.closest("[data-item],[data-closes]")) setTimeout(() => dlg.open && dlg.close(), 0);
    });
    doc.addEventListener("keydown", (e) => {
      if (!(e.metaKey || e.ctrlKey) || e.altKey || e.key.length !== 1) return;
      const dlg = doc.querySelector('dialog[data-shortcut="mod+' + e.key.toLowerCase() + '"]');
      if (dlg) { e.preventDefault(); if (dlg.open) dlg.close(); else openDialog(dlg); }
    });

    // ── carrying: a card to a place (drop), an item to a position (reorder)
    let carry = null;
    // what scrolls under a carried card: the root itself, or a part of it
    const stripOf = (root) => (root.matches("[data-scrolls]") ? root : root.querySelector("[data-scrolls]") || root);
    const placesOf = (root) => [...root.querySelectorAll("[data-drop]")];
    const placeName = (root, key) => {
      const p = placesOf(root).find((x) => x.getAttribute("data-drop") === key);
      return p ? (p.getAttribute("aria-label") || key) : key;
    };
    const ghostOf = (el, r) => {
      const g = el.cloneNode(true);
      g.removeAttribute("id"); g.querySelectorAll("[id]").forEach((n) => n.removeAttribute("id"));
      g.setAttribute("data-ghost", ""); g.setAttribute("aria-hidden", "true");
      Object.assign(g.style, { position: "fixed", left: r.left + "px", top: r.top + "px", width: r.width + "px",
                               height: r.height + "px", margin: "0", pointerEvents: "none", zIndex: "60" });
      doc.body.appendChild(g);
      return g;
    };
    const setOver = (c, place) => {
      if (c.over === place) return;
      if (c.over) c.over.removeAttribute("data-over");
      c.over = place;
      if (place) place.setAttribute("data-over", "");
    };
    const clearPlaces = (c) => {
      c.el.removeAttribute("data-lifted");
      placesOf(c.root).forEach((p) => ["data-can-drop", "data-cannot-drop", "data-over"].forEach((a) => p.removeAttribute(a)));
    };

    const liftCard = (c) => {
      c.lifted = true;
      c.allowed = (c.el.getAttribute("data-to") || "").split(/\s+/).filter(Boolean);
      c.el.setAttribute("data-lifted", "");
      placesOf(c.root).forEach((p) =>
        p.setAttribute(c.allowed.includes(p.getAttribute("data-drop")) ? "data-can-drop" : "data-cannot-drop", ""));
      if (c.touch && navigator.vibrate) navigator.vibrate(8);
      say("Lifted " + labelOf(c.el) + ". " + (c.allowed.length
        ? "It can go to " + c.allowed.map((k) => placeName(c.root, k)).join(", ") + "." + (c.kb ? " Left and Right choose, Space drops, Escape cancels." : "")
        : "It has nowhere to go."));
    };
    const dropCard = (c) => {
      const to = c.over && c.over.getAttribute("data-drop");
      const ok = to && c.allowed.includes(to);
      if (c.ghost) {
        if (ok) { c.ghost.style.transition = "opacity .15s ease"; c.ghost.style.opacity = "0"; }
        else {
          const r = c.el.getBoundingClientRect();
          c.ghost.style.transition = "transform .2s cubic-bezier(.2,.8,.2,1)";
          c.ghost.style.transform = "translate(" + (r.left - parseFloat(c.ghost.style.left)) + "px," + (r.top - parseFloat(c.ghost.style.top)) + "px)";
        }
        const g = c.ghost; setTimeout(() => g.remove(), 210);
      }
      clearPlaces(c);
      c.scroll = 0;
      if (c.strip) c.strip.style.scrollSnapType = c.snap || "";
      if (ok) { commit(c.el, to); say("Moved to " + placeName(c.root, to) + "."); }
      else if (to) say(labelOf(c.el) + " cannot go to " + placeName(c.root, to) + ".");
      else say("Cancelled.");
    };

    const rowsOf = (root) => [...root.querySelectorAll("[data-item]")].filter((el) => el.closest("[data-fold]") === root && !el.hidden);
    const liftRow = (c) => {
      c.lifted = true;
      c.items = rowsOf(c.root);
      // what a previous carry left (a held order awaiting its patch) is let go
      // before anything is measured
      c.items.forEach((el) => { el.style.transition = "none"; el.style.transform = ""; });
      void c.root.offsetHeight;
      c.items.forEach((el) => { el.style.transition = ""; });
      c.from = c.items.indexOf(c.el);
      c.to = c.from;
      c.rects = c.items.map((el) => el.getBoundingClientRect());
      c.h = c.rects[c.from].height + (c.items.length > 1 ? Math.abs(c.rects[Math.min(1, c.items.length - 1)].top - c.rects[0].bottom) : 0);
      c.el.setAttribute("data-lifted", "");
      c.root.setAttribute("data-reordering", "");
      say("Lifted " + labelOf(c.el) + ". Position " + (c.from + 1) + " of " + c.items.length + "." + (c.kb ? " Up and Down move, Space drops, Escape cancels." : ""));
    };
    const showRows = (c, dy) => {
      // the carried row follows; the ones it passes make room
      c.items.forEach((el, i) => {
        if (el === c.el) return;
        let shift = 0;
        if (c.from < c.to && i > c.from && i <= c.to) shift = -c.h;
        if (c.from > c.to && i >= c.to && i < c.from) shift = c.h;
        el.style.transform = shift ? "translateY(" + shift + "px)" : "";
      });
      c.el.style.transform = "translateY(" + (dy == null ? (c.to - c.from) * c.h : dy) + "px)";
    };
    const endRows = (c, ok) => {
      const order = c.items.slice(0);
      order.splice(c.from, 1);
      order.splice(c.to, 0, c.el);
      c.el.removeAttribute("data-lifted");
      const clear = () => { c.items.forEach((el) => { el.style.transition = "none"; el.style.transform = ""; void el.offsetHeight; el.style.transition = ""; }); c.root.removeAttribute("data-reordering"); };
      if (ok && c.to !== c.from) {
        // hold the new order until the server's patch lands in it
        showRows(c, null);
        const keys = order.map((el) => el.getAttribute("data-item"));
        const watch = new MutationObserver(() => { watch.disconnect(); clear(); });
        watch.observe(c.root, { childList: true, subtree: true });
        setTimeout(() => { watch.disconnect(); clear(); }, 1500);
        commit(c.root, keys.join(","));
        say("Dropped. Position " + (c.to + 1) + " of " + c.items.length + ".");
      } else { clear(); say(ok ? "Dropped where it was." : "Cancelled. Back at position " + (c.from + 1) + "."); }
    };

    doc.addEventListener("pointerdown", (e) => {
      if (e.button !== 0 || carry) return;
      const handle = e.target.closest && e.target.closest("[data-handle]");
      const card = e.target.closest && e.target.closest("[data-carry]");
      if (handle) {
        const root = rootOf(handle); const el = handle.closest("[data-item]");
        if (!root || !el || !has(specOf(root), "reorder")) return;
        e.preventDefault();
        carry = { kind: "row", root, el, id: e.pointerId, y: e.clientY, lifted: false, touch: e.pointerType === "touch" };
        return;
      }
      // a card may be taken by its title too: a press that moves is a carry,
      // and the click that would follow it is swallowed; one that does not move
      // is still the title's own press
      if (!card || e.target.closest("input,select,textarea,[data-trigger]")) return;
      const root = rootOf(card); if (!root || !has(specOf(root), "drop")) return;
      carry = { kind: "card", root, el: card, id: e.pointerId, x: e.clientX, y: e.clientY, lifted: false, touch: e.pointerType === "touch" };
      // a finger lifts by holding still; moving first is a scroll
      if (carry.touch) { const c = carry; c.timer = setTimeout(() => { if (carry === c && !c.lifted) { begin(c, c.x, c.y); } }, 300); }
    });
    let swallow = false;
    doc.addEventListener("click", (e) => { if (swallow) { swallow = false; e.preventDefault(); e.stopPropagation(); } }, true);
    const begin = (c, x, y) => {
      swallow = true;
      setTimeout(() => { swallow = false; }, 1500);
      if (c.kind === "card") {
        const r = c.el.getBoundingClientRect();
        c.dx = x - r.left; c.dy = y - r.top;
        c.ghost = ghostOf(c.el, r);
        // snapping would pull each small scroll back; it returns on the drop
        const strip = stripOf(c.root);
        c.snap = strip.style.scrollSnapType; strip.style.scrollSnapType = "none"; c.strip = strip;
        liftCard(c);
      } else liftRow(c);
    };
    const track = (c, e) => {
      if (c.kind === "card") {
        c.ghost.style.transform = "translate(" + (e.clientX - c.dx - parseFloat(c.ghost.style.left)) + "px," +
                                  (e.clientY - c.dy - parseFloat(c.ghost.style.top)) + "px) rotate(1.5deg)";
        c.px = e.clientX; c.py = e.clientY;
        const under = doc.elementFromPoint(e.clientX, e.clientY);
        const place = under && under.closest && under.closest("[data-drop]");
        setOver(c, place && c.root.contains(place) ? place : null);
        // held near an edge of a board wider than its place, the board keeps moving
        const strip = stripOf(c.root);
        const sr = strip.getBoundingClientRect();
        c.scroll = e.clientX > sr.right - 56 ? 12 : e.clientX < sr.left + 56 ? -12 : 0;
        if (c.scroll && !c.rolling) {
          c.rolling = true;
          const roll = () => {
            if (carry !== c || !c.scroll) { c.rolling = false; return; }
            strip.scrollLeft += c.scroll;
            const u = doc.elementFromPoint(c.px, c.py);
            const pl = u && u.closest && u.closest("[data-drop]");
            setOver(c, pl && c.root.contains(pl) ? pl : null);
            requestAnimationFrame(roll);
          };
          requestAnimationFrame(roll);
        }
      } else {
        const dy = e.clientY - c.y;
        const mid = c.rects[c.from].top + c.rects[c.from].height / 2 + dy;
        let to = 0;
        c.rects.forEach((r, i) => { if (mid > r.top + r.height / 2) to = i; });
        if (to !== c.to) { c.to = to; if (navigator.vibrate && c.touch) navigator.vibrate(4); }
        showRows(c, dy);
      }
    };
    doc.addEventListener("pointermove", (e) => {
      const c = carry; if (!c || e.pointerId !== c.id) return;
      if (!c.lifted) {
        const far = Math.hypot(e.clientX - (c.x ?? e.clientX), e.clientY - c.y) > 4;
        if (c.kind === "card" && c.touch) { if (far) { clearTimeout(c.timer); carry = null; } return; }
        if (!far) return;
        begin(c, e.clientX, e.clientY);
      }
      e.preventDefault();
      track(c, e);
    }, { passive: false });
    doc.addEventListener("touchmove", (e) => { if (carry && carry.lifted) e.preventDefault(); }, { passive: false });
    const finish = (e, ok) => {
      const c = carry; if (!c || (e && e.pointerId !== c.id)) return;
      clearTimeout(c.timer); carry = null;
      if (!c.lifted) return;
      // where the pointer was let go is where it lands, whatever moves were coalesced
      if (ok && e && !c.kb) track(c, e);
      if (c.kind === "card") { if (!ok) setOver(c, null); dropCard(c); } else endRows(c, ok);
    };
    doc.addEventListener("pointerup", (e) => finish(e, true));
    doc.addEventListener("pointercancel", (e) => finish(e, false));

    // the same carrying, by keyboard
    doc.addEventListener("keydown", (e) => {
      if (e.ctrlKey || e.metaKey || e.altKey) return;
      const c = carry;
      if (c && c.kb) {
        if (c.kind === "card") {
          const ps = placesOf(c.root).filter((p) => c.allowed.includes(p.getAttribute("data-drop")));
          if (e.key === "ArrowRight" || e.key === "ArrowLeft" || e.key === "ArrowDown" || e.key === "ArrowUp") {
            e.preventDefault();
            if (!ps.length) return;
            const i = ps.indexOf(c.over);
            const n = ps[(i + (e.key === "ArrowRight" || e.key === "ArrowDown" ? 1 : ps.length - 1) + (i < 0 ? 1 : 0)) % ps.length];
            setOver(c, n); if (n.scrollIntoView) n.scrollIntoView({ inline: "nearest", block: "nearest" });
            say(n.getAttribute("aria-label") || n.getAttribute("data-drop"));
            return;
          }
          if (e.key === " " || e.key === "Enter") { e.preventDefault(); carry = null; dropCard(c); return; }
          if (e.key === "Escape" || e.key === "Tab") { if (e.key === "Escape") e.preventDefault(); carry = null; setOver(c, null); dropCard(c); return; }
        } else {
          if (e.key === "ArrowDown" || e.key === "ArrowUp") {
            e.preventDefault();
            c.to = Math.max(0, Math.min(c.items.length - 1, c.to + (e.key === "ArrowDown" ? 1 : -1)));
            showRows(c, null);
            say("Position " + (c.to + 1) + " of " + c.items.length + ".");
            return;
          }
          if (e.key === " " || e.key === "Enter") { e.preventDefault(); carry = null; endRows(c, true); c.el.querySelector("[data-handle]")?.focus(); return; }
          if (e.key === "Escape" || e.key === "Tab") { if (e.key === "Escape") e.preventDefault(); carry = null; endRows(c, false); return; }
        }
        return;
      }
      if (e.key !== " " && e.key !== "Enter") return;
      const handle = e.target.closest && e.target.closest("[data-handle]");
      if (handle) {
        const root = rootOf(handle); const el = handle.closest("[data-item]");
        if (!root || !el || !has(specOf(root), "reorder")) return;
        e.preventDefault();
        carry = { kind: "row", root, el, kb: true, y: 0 };
        liftRow(carry);
        return;
      }
      const card = e.target.matches && e.target.matches("[data-carry]") ? e.target : null;
      if (!card) return;
      const root = rootOf(card); if (!root || !has(specOf(root), "drop")) return;
      e.preventDefault();
      carry = { kind: "card", root, el: card, kb: true };
      liftCard(carry);
      const first = placesOf(root).find((p) => carry.allowed.includes(p.getAttribute("data-drop")));
      if (first) setOver(carry, first);
    });

    // ── a range of rows, by shift-click ──────────────────────────────────
    doc.addEventListener("click", (e) => {
      const box = e.target.closest && e.target.closest("[data-range]");
      if (!box) return;
      const root = box.closest("[data-fold]") || box.closest("[data-ranges]");
      if (!root) return;
      const boxes = [...root.querySelectorAll("[data-range]")];
      // the anchor is a row's key: a patch may have replaced its element
      const anchor = anchorKey && boxes.find((x) => x.getAttribute("data-range") === anchorKey);
      if (e.shiftKey && anchor) {
        e.preventDefault(); e.stopPropagation();
        const a = boxes.indexOf(anchor), b = boxes.indexOf(box);
        const on = box.getAttribute("aria-checked") !== "true";
        const span = boxes.slice(Math.min(a, b), Math.max(a, b) + 1).map((x) => x.getAttribute("data-range"));
        const now = boxes.filter((x) => x.getAttribute("aria-checked") === "true").map((x) => x.getAttribute("data-range"));
        const next = on ? [...new Set([...now, ...span])] : now.filter((k) => !span.includes(k));
        commit(root, next.join(","));
        say((on ? "Selected " : "Cleared ") + span.length + " rows.");
      }
      anchorKey = box.getAttribute("data-range");
    }, true);
    let anchorKey = null;

    // ── toast: leaves on its own, unless it is being read ────────────────
    const timeToast = (t) => {
      if (t.__timed) return;
      t.__timed = true;
      let left = Number(t.getAttribute("data-ttl") || 6000), since = Date.now(), timer = null;
      const run = () => { since = Date.now(); timer = setTimeout(() => t.setAttribute("data-gone", ""), left); t.removeAttribute("data-paused"); };
      const hold = () => { clearTimeout(timer); left -= Date.now() - since; t.setAttribute("data-paused", ""); };
      t.addEventListener("pointerenter", hold); t.addEventListener("pointerleave", run);
      t.addEventListener("focusin", hold); t.addEventListener("focusout", run);
      run();
    };
    // ── a view that threw: the page keeps its last good state, and says so ──
    // live.socket sends ["fault", phase] (live:fault). The notice lives outside
    // #live-root, so no patch can remove it; recovery (phase null) does.
    doc.addEventListener("live:fault", (e) => {
      let stack = doc.getElementById("loom-fault");
      if (!e.detail || !e.detail.phase) { if (stack) stack.remove(); return; }
      if (stack) return;
      stack = doc.createElement("section");
      stack.id = "loom-fault";
      stack.setAttribute("data-part", "toast-stack");
      stack.setAttribute("aria-label", "Messages");
      const t = doc.createElement("div");
      t.setAttribute("data-part", "toast");
      t.setAttribute("role", "alert");
      t.setAttribute("data-tone", "danger");
      const p = doc.createElement("span");
      p.setAttribute("data-part", "hint");
      p.style.color = "inherit";
      p.textContent = e.detail.phase === "mount"
        ? "This page could not be drawn. Change what you just did, or reload."
        : "That change could not be shown. The page keeps what it last showed; change what you just did to continue.";
      t.appendChild(p);
      stack.appendChild(t);
      doc.body.appendChild(stack);
    });
    bindMotifs(doc, say);
    // A controlled dialog exists for as long as its owner keeps it mounted.
    // Use the browser's modal focus trap and return to the original field on removal.
    const openers = new Map();
    const scan = () => {
      doc.querySelectorAll("[data-toast]:not([data-gone])").forEach(timeToast);
      for (const [dlg, opener] of openers) {
        if (dlg.isConnected) continue;
        openers.delete(dlg);
        if (opener?.isConnected && doc.activeElement === doc.body) opener.focus({preventScroll:true});
      }
      for (const dlg of doc.querySelectorAll("dialog[data-mounted-modal]")) {
        if (openers.has(dlg) || !dlg.showModal) continue;
        openers.set(dlg, doc.activeElement);
        dlg.removeAttribute("open");
        openDialog(dlg);
        dlg.addEventListener("cancel", e => {
          e.preventDefault();
          dlg.querySelector("[data-dismiss]")?.click();
        });
      }
    };
    scan();
    if (globalThis.MutationObserver) new MutationObserver(scan).observe(doc.documentElement, { childList: true, subtree: true });
  }

  // ── motifs: what ui.patterns.* declare and the wire does not carry ─────
  function bindMotifs(doc, say) {
    const editable = (t) => t && t.matches && t.matches("input:not([type=range]):not([type=checkbox]):not([type=hidden]),textarea,select,[contenteditable]");
    const shownEl = (el) => !el.closest("[hidden]") && !el.closest("[inert]") && el.getAttribute("aria-disabled") !== "true" && !el.disabled;

    // DECLARED KEYS: a press says which keys are its own (data-keys="j ArrowDown";
    // not data-key, which is the differ's name for a keyed child).
    // A key outside a field, with no modifier, presses it. Inside an open dialog
    // only that dialog's keys count: focus belongs to the innermost motif.
    doc.addEventListener("keydown", (e) => {
      if (e.defaultPrevented || e.metaKey || e.ctrlKey || e.altKey) return;
      if (editable(e.target) && e.key !== "Escape") return;
      const open = [...doc.querySelectorAll("dialog[open]")].pop();
      const scope = open || doc;
      const hit = [...scope.querySelectorAll("[data-keys]")].find((el) =>
        el.getAttribute("data-keys").split(" ").includes(e.key) && shownEl(el) &&
        (open || !el.closest("dialog")));
      if (!hit) return;
      e.preventDefault();
      hit.click();
    });

    // ENTRY: a field that sends on Enter (data-enter=ID of its press), and takes
    // a suggestion on Tab (the one under the cursor, else the first).
    doc.addEventListener("keydown", (e) => {
      const t = e.target;
      if (!(t && t.matches && t.matches("input[data-enter]"))) return;
      const root = t.closest("[data-entry]") || doc;
      const sugg = [...root.querySelectorAll("[data-suggest]")].filter(shownEl);
      const at = sugg.findIndex((el) => el.hasAttribute("data-cursor"));
      if ((e.key === "ArrowDown" || e.key === "ArrowUp") && sugg.length) {
        e.preventDefault();
        const next = at < 0 ? (e.key === "ArrowDown" ? 0 : sugg.length - 1)
                            : (at + (e.key === "ArrowDown" ? 1 : -1) + sugg.length) % sugg.length;
        sugg.forEach((el, i) => (i === next ? el.setAttribute("data-cursor", "") : el.removeAttribute("data-cursor")));
        say(sugg[next].textContent.trim());
        return;
      }
      if (e.key === "Tab" && !e.shiftKey && sugg.length) {
        e.preventDefault();
        (sugg[at] || sugg[0]).click();
        return;
      }
      if (e.key === "Enter") {
        e.preventDefault();
        if (at >= 0) { sugg[at].click(); return; }
        const b = doc.getElementById(t.getAttribute("data-enter"));
        if (b) b.click();
      }
    });
    // The page narrows what is offered by the word being typed, at once: the
    // server's list may be a keystroke or two behind. A suggestion says what
    // it matches (data-match: its sign, then words) and what it completes to
    // (data-complete); the page replaces the word, so nothing typed since the
    // server last answered is lost, and the field's own input event tells the
    // server.
    const lastWord = (v) => (/\s$/.test(v) ? "" : (v.split(/\s+/).pop() || ""));
    const narrow = (input) => {
      const root = input.closest("[data-entry]"); if (!root) return;
      const w = lastWord(input.value).toLowerCase();
      const all = [...root.querySelectorAll("[data-suggest]")];
      let shown = 0;
      all.forEach((el) => {
        const m = (el.getAttribute("data-match") || "").toLowerCase().split(" ");
        const sign = m[0] || "";
        const rest = w.startsWith(sign) ? w.slice(sign.length) : null;
        const ok = rest !== null && sign !== "" && m.slice(1).some((x) => x.startsWith(rest));
        el.hidden = !ok;
        if (!ok) el.removeAttribute("data-cursor");
        if (ok) shown++;
      });
      const box = root.querySelector("[data-suggestions]");
      if (box) box.hidden = shown === 0;
    };
    doc.addEventListener("input", (e) => {
      const t = e.target;
      if (t && t.matches && t.matches("input[data-enter]")) narrow(t);
    });
    // a patch may bring the server's list while the field has moved on
    if (globalThis.MutationObserver) {
      new MutationObserver(() => doc.querySelectorAll("[data-entry] input[data-enter]").forEach((i) => {
        if (doc.activeElement === i) narrow(i);
      })).observe(doc.documentElement, { childList: true, subtree: true });
    }
    doc.addEventListener("click", (e) => {
      const s = e.target.closest && e.target.closest("[data-suggest]");
      if (!s) return;
      const f = (s.closest("[data-entry]") || doc).querySelector("input[data-enter]");
      if (!f) return;
      e.preventDefault(); e.stopPropagation();
      const v = f.value, w = lastWord(v);
      f.value = v.slice(0, v.length - w.length) + s.getAttribute("data-complete") + " ";
      f.dispatchEvent(new Event("input", { bubbles: true }));
      f.focus(); const n = f.value.length; try { f.setSelectionRange(n, n); } catch (_e) {}
      say(s.textContent.trim());
    }, true);
    // after a chip is taken out, the field keeps focus and its caret at the end
    doc.addEventListener("click", (e) => {
      const s = e.target.closest && e.target.closest("[data-remove-chip]");
      if (!s) return;
      const f = (s.closest("[data-entry]") || doc).querySelector("input[data-enter]");
      if (f) setTimeout(() => { f.focus(); const n = f.value.length; try { f.setSelectionRange(n, n); } catch (_e) {} }, 0);
    });

    // QUICK ADD, READ IN THE PAGE. When ui.internal.live built the reader for this
    // page (/ui/page/…/boot.mjs sets globalThis.LoomRead: the namespace
    // ui.patterns.input.read compiled), quick add is a Live region: the server
    // sends its model and never patches inside it. The line is read here as
    // it is typed and drawn with the reader's own markup, so the tokens follow
    // the caret with no round trip and no patch can move the field. The field
    // and its press carry no wire binding: the server hears the line once,
    // sent ({text}), parses it again against the store, and answers in the
    // model — :sent (the outcome's seq: it became a thing) or :error.
    const quickAdd = (el, model, live) => {
      let m = model, lastSent = model && model.sent != null ? model.sent : null, waiting = null;
      const input = el.querySelector("input[data-enter]");
      const says = el.querySelector("[data-understood]");
      const press = input && doc.getElementById(input.getAttribute("data-enter"));
      const err = el.querySelector("[data-part=error]");
      const showError = (why) => {
        if (!err) return;
        err.textContent = why || ""; err.hidden = !why;
      };
      const draw = () => {
        const R = globalThis.LoomRead;
        if (!R || !says || !input) return false;
        const r = R["understand-page"](m, input.value, Date.now());
        says.replaceChildren(...(r.tree || []).map((x) => live.render(x)));
        el.toggleAttribute("data-refused", !!r.refused);
        return true;
      };
      const onInput = (e) => { if (e.target === input) { draw(); showError(null); } };
      const onClick = (e) => {
        const x = e.target.closest && e.target.closest("[data-without]");
        if (x && el.contains(x)) {
          e.preventDefault();
          input.value = x.getAttribute("data-without");
          input.dispatchEvent(new Event("input", { bubbles: true }));
          return;
        }
        if (press && e.target.closest && e.target.closest("button") === press) {
          e.preventDefault();
          const text = input.value.trim();
          if (!text || !m || !m.send) return;
          waiting = text;
          el.setAttribute("data-sending", "");
          live.dispatch(m.send, { text });
        }
      };
      const onReady = () => draw();
      el.addEventListener("input", onInput);
      el.addEventListener("click", onClick, true);
      doc.addEventListener("loom:read", onReady);
      if (input && input.value) draw();
      return {
        update(next) {
          m = next || m;
          if (m.sent != null && m.sent !== lastSent) {
            lastSent = m.sent;
            // only the line that was sent is cleared: words typed since stay
            if (waiting !== null && input.value.trim() === waiting) input.value = "";
            waiting = null;
            el.removeAttribute("data-sending");
          }
          if (m.error) { waiting = null; el.removeAttribute("data-sending"); }
          showError(m.error);
          draw();
        },
        dispose() {
          el.removeEventListener("input", onInput);
          el.removeEventListener("click", onClick, true);
          doc.removeEventListener("loom:read", onReady);
        },
      };
    };
    if (globalThis.Live && Live.registerRegion && !globalThis.__loomQuickAdd) {
      globalThis.__loomQuickAdd = true;
      Live.registerRegion("ui/quick-add", quickAdd);
    }

    // EDITABLE (ui.patterns.forms.edit): a value read and edited in the same place. The
    // words are the page's own (contenteditable); the things they point at
    // are atoms the caret steps over. The page reads the value back off what
    // it shows — words are text, an atom carries its sign and key — so there
    // is no second model to keep in step. The server draws; this keeps.
    const initialsOf = (s) => String(s || "").split(/\s+/).filter(Boolean).slice(0, 2).map((w) => w[0]).join("").toUpperCase();
    const editableRegion = (el, model, live) => {
      let m = model || {};
      let editSend = null;
      const box = el.querySelector("[data-edit-runs]");
      const menu = el.querySelector("[data-edit-menu]");
      const head = el.querySelector("[data-edit-menu-head]");
      const status = el.querySelector("[data-edit-status]");
      const errEl = el.querySelector("[data-edit-error]");
      if (!box || box.getAttribute("contenteditable") !== "true") return { update(n) { m = n || m; }, dispose() {} };
      const prose = () => m.as === "prose";
      // what the store holds, as this page would write it back: a stored value
      // may say the same thing another way (an old bare @grace), and reading
      // it and leaving must not write it again
      const canon = (runs) => (runs || []).map((r) => (r.atom != null ? r.atom + "[" + r.key + "]" : r.text || "")).join("");
      const tidyCanon = (runs) => (prose() ? canon(runs).replace(/[\s\n]+$/, "").replace(/^\n+/, "") : canon(runs).replace(/\n/g, " ").trim());
      let was = tidyCanon(m.runs);
      let waiting = null;        // what was sent and not answered yet
      let trigger = null;        // a sign being typed: {node, start, end, sigil, query}
      let replacing = null;      // an atom being chosen again
      let elsewhere = false;     // the stored value changed under words not yet kept
      let flash = null;
      const signLabel = (sg) => ((m.signs || []).find((x) => x.sigil === sg) || {}).label || "";

      // ── reading the value back ──────────────────────────────────────
      const read = () => {
        let out = "";
        const walk = (n) => {
          for (const c of n.childNodes) {
            if (c.nodeType === 3) out += c.data.replace(/ /g, " ").replace(/​/g, "");
            else if (c.nodeType === 1) {
              if (c.hasAttribute("data-atom")) out += c.getAttribute("data-atom") + "[" + c.getAttribute("data-key") + "]";
              else if (c.tagName === "BR") out += "\n";
              else if (c.tagName !== "TEMPLATE") {
                if ((c.tagName === "DIV" || c.tagName === "P") && out && !out.endsWith("\n")) out += "\n";
                walk(c);
              }
            }
          }
        };
        walk(box);
        return out;
      };
      const clean = (v) => (prose() ? v.replace(/[\s\n]+$/, "").replace(/^\n+/, "") : v.replace(/\n/g, " ").trim());

      // ── drawing what the server drew ────────────────────────────────
      const atomFor = (sigil, key, label, missing) => {
        const t = [...el.querySelectorAll("template[data-atom-template]")].find((x) => x.getAttribute("data-atom-template") === sigil);
        const a = t && t.content.firstElementChild ? t.content.firstElementChild.cloneNode(true) : doc.createElement("span");
        a.setAttribute("data-atom", sigil); a.setAttribute("data-key", key); a.setAttribute("contenteditable", "false");
        a.toggleAttribute("data-missing", !!missing);
        const l = a.querySelector("[data-atom-label]"); if (l) l.textContent = label; else a.textContent = label;
        const f = a.querySelector("[data-atom-face]"); if (f) f.textContent = initialsOf(label);
        a.setAttribute("aria-label", (signLabel(sigil) + " " + label).trim());
        return a;
      };
      const draw = (runs) => {
        box.replaceChildren(...(runs || []).map((r) => (r.atom != null
          ? atomFor(r.atom, String(r.key), String(r.label), r.missing)
          : doc.createTextNode(r.text || ""))));
        settle();
      };

      // ── what to know while editing ──────────────────────────────────
      const setStatus = (parts, shown) => {
        if (!status) return;
        status.replaceChildren(...parts.filter(Boolean).map((p) => {
          const s = doc.createElement("span"); s.textContent = p.text;
          if (p.over) s.setAttribute("data-over", "");
          return s;
        }));
        status.toggleAttribute("data-shown", !!shown);
      };
      const showError = (why) => {
        if (!errEl) return;
        errEl.textContent = why || ""; errEl.hidden = !why;
        // a reason replaces the hint: the two never stack
        if (why && status) status.removeAttribute("data-shown");
      };
      const counted = () => {
        if (!m.max) return null;
        const n = clean(read()).length, left = m.max - n;
        if (left < 0) return { text: (-left) + " over", over: true };
        if (left <= Math.max(10, Math.round(m.max * 0.2))) return { text: left + " left" };
        return null;
      };
      const settle = () => {
        const v = read();
        box.toggleAttribute("data-empty", v.replace(/\s/g, "") === "");
        const c = counted();
        box.toggleAttribute("data-invalid", !!(c && c.over));
        if (doc.activeElement === box && !el.hasAttribute("data-saving"))
          setStatus([elsewhere ? { text: "Changed elsewhere meanwhile · Esc takes the new words", over: true } : { text: m.keys || "" }, c], true);
      };

      // ── a sign, and what it can point at ────────────────────────────
      const options = () => (menu ? [...menu.querySelectorAll("[data-sigil]")] : []);
      const shown = () => options().filter((o) => !o.hidden);
      const closeMenu = () => {
        if (!menu) return;
        const was = !menu.hidden;
        menu.hidden = true; trigger = null;
        if (was && doc.activeElement === box) setTimeout(settle, 0);
        if (replacing) { replacing.removeAttribute("data-chosen"); replacing = null; }
        options().forEach((o) => o.removeAttribute("data-cursor"));
        box.removeAttribute("aria-activedescendant");
      };
      const cursorTo = (o) => {
        options().forEach((x) => x.toggleAttribute("data-cursor", x === o));
        if (o) { if (!o.id) o.id = el.id + "-o-" + Math.random().toString(36).slice(2, 8); box.setAttribute("aria-activedescendant", o.id); o.scrollIntoView({ block: "nearest" }); }
      };
      const openMenu = (sigil, query, at) => {
        if (!menu) return;
        const q = (query || "").toLowerCase();
        let n = 0;
        options().forEach((o) => {
          const ok = o.getAttribute("data-sigil") === sigil &&
            (q === "" || (o.getAttribute("data-match") || "").split(/\s+/).some((w) => w.startsWith(q)));
          o.hidden = !ok || n >= 8; if (ok) n++;
        });
        if (n === 0) { menu.hidden = true; return; }
        if (head) head.textContent = signLabel(sigil) + (q ? " · " + q : "");
        menu.hidden = false;
        // what can be pointed at is the one thing under the words meanwhile
        if (status) status.removeAttribute("data-shown");
        const er = el.getBoundingClientRect();
        const left = Math.max(0, Math.min(at.left - er.left, el.clientWidth - menu.offsetWidth));
        menu.style.left = left + "px"; menu.style.top = (at.bottom - er.top + 6) + "px";
        const c = shown().find((o) => o.hasAttribute("data-cursor")) || shown()[0];
        cursorTo(c);
      };
      const caretRect = (r) => {
        const rs = r.getClientRects();
        if (rs.length) return rs[rs.length - 1];
        const n = r.startContainer.nodeType === 3 ? r.startContainer.parentNode : r.startContainer;
        return n.getBoundingClientRect();
      };
      const look = () => {
        const sel = getSelection();
        if (!sel.rangeCount) return closeMenu();
        const r = sel.getRangeAt(0);
        const n = r.startContainer;
        if (!r.collapsed || n.nodeType !== 3 || !box.contains(n)) return closeMenu();
        const before = n.data.slice(0, r.startOffset);
        const mm = before.match(/(^|[\s(\["'“])([@#^])([^\s@#^\[\]]{0,40})$/);
        if (!mm || !(m.signs || []).some((x) => x.sigil === mm[2])) return closeMenu();
        trigger = { node: n, start: r.startOffset - mm[2].length - mm[3].length, end: r.startOffset, sigil: mm[2], query: mm[3] };
        openMenu(mm[2], mm[3], caretRect(r));
      };
      const pick = (o) => {
        if (!o) return;
        const a = atomFor(o.getAttribute("data-sigil"), o.getAttribute("data-ref"), o.getAttribute("data-label"));
        const sel = getSelection();
        if (replacing) {
          replacing.replaceWith(a);
        } else if (trigger) {
          const { node, start, end } = trigger;
          const after = node.splitText(end);
          node.data = node.data.slice(0, start);
          // a hard space: a plain one at the end of an editable may be dropped
          const space = doc.createTextNode(/^[ \u00a0]/.test(after.data) ? "" : "\u00a0");
          after.parentNode.insertBefore(a, after);
          after.parentNode.insertBefore(space, after);
        } else return;
        closeMenu();
        // the caret goes after the atom (and its space), where typing goes on
        const next = a.nextSibling;
        const r = doc.createRange();
        if (next && next.nodeType === 3) r.setStart(next, next.data.length > 0 && /[ \u00a0]/.test(next.data[0]) ? 1 : 0);
        else r.setStartAfter(a);
        r.collapse(true); sel.removeAllRanges(); sel.addRange(r);
        box.focus();
        settle();
        say(signLabel(a.getAttribute("data-atom")) + " " + o.getAttribute("data-label"));
      };

      // ── keeping, and putting back ───────────────────────────────────
      const keep = () => {
        const v = clean(read());
        if (v === was || v === waiting) return true;
        const c = counted();
        if (c && c.over) {
          showError("This holds " + m.max + " characters; it has " + v.length + ". Shorten it to keep it.");
          return false;
        }
        if (!m.send) return true;
        waiting = v; showError(null); elsewhere = false;
        el.setAttribute("data-saving", "");
        setStatus([{ text: "Keeping…" }], true);
        live.dispatch(editSend || m.send, { value: v });
        editSend = null;
        return true;
      };
      const putBack = () => { editSend = null; closeMenu(); showError(null); elsewhere = false; draw(m.runs); };

      const onKey = (e) => {
        if (menu && !menu.hidden) {
          const all = shown(), i = all.findIndex((o) => o.hasAttribute("data-cursor"));
          if (e.key === "ArrowDown" || e.key === "ArrowUp") {
            e.preventDefault();
            cursorTo(all[(i + (e.key === "ArrowDown" ? 1 : all.length - 1)) % all.length]);
            return;
          }
          if (e.key === "Enter" || e.key === "Tab") { e.preventDefault(); pick(all[i] || all[0]); return; }
          if (e.key === "Escape") { e.preventDefault(); e.stopPropagation(); closeMenu(); return; }
        }
        if (e.key === "Escape") { e.preventDefault(); e.stopPropagation(); putBack(); box.blur(); return; }
        if (e.key === "Enter" && (!prose() || e.metaKey || e.ctrlKey)) {
          e.preventDefault();
          if (keep()) box.blur();
          return;
        }
        if (e.key === "Enter" && prose()) {
          e.preventDefault();
          doc.execCommand("insertLineBreak");
        }
      };
      const onBefore = (e) => {
        const t = e.inputType || "";
        // the value is words and atoms: no bold, no pasted styles
        if (t.startsWith("format")) { e.preventDefault(); return; }
        if (t === "insertFromPaste" || t === "insertFromDrop" || t === "insertReplacementText") {
          const dt = e.dataTransfer || null;
          const text = dt ? dt.getData("text/plain") : null;
          if (text == null) return;
          e.preventDefault();
          doc.execCommand("insertText", false, prose() ? text : text.replace(/\s*\n\s*/g, " "));
        }
        if (!prose() && (t === "insertParagraph" || t === "insertLineBreak")) e.preventDefault();
      };
      const onPaste = (e) => {
        const text = e.clipboardData && e.clipboardData.getData("text/plain");
        if (text == null) return;
        e.preventDefault();
        doc.execCommand("insertText", false, prose() ? text : text.replace(/\s*\n\s*/g, " "));
      };
      const onInput = () => {
        if (editSend == null) editSend = m.send;
        // typing ends choosing an atom again: the words go on from the caret
        if (replacing) { replacing.removeAttribute("data-chosen"); replacing = null; }
        showError(null); settle(); look();
      };
      // the caret moving looks for a sign under it; not while an atom is being chosen again
      const onSelect = () => { if (doc.activeElement === box && !replacing) look(); };
      const onFocus = () => { settle(); };
      const onOut = (e) => {
        if (e.relatedTarget && el.contains(e.relatedTarget)) return;
        closeMenu();
        keep();
        if (!el.hasAttribute("data-saving")) setStatus([], false);
      };
      const onDown = (e) => {
        const o = e.target.closest && e.target.closest("[data-sigil]");
        if (o && menu && menu.contains(o)) { e.preventDefault(); pick(o); return; }
        // an atom pressed is chosen again from what its sign can point at
        const a = e.target.closest && e.target.closest("[data-atom]");
        if (a && box.contains(a)) {
          e.preventDefault();
          if (replacing) replacing.removeAttribute("data-chosen");
          replacing = a; trigger = null; a.setAttribute("data-chosen", "");
          if (doc.activeElement !== box) box.focus({ preventScroll: true });
          const r = doc.createRange(); r.setStartAfter(a); r.collapse(true);
          const sel = getSelection(); sel.removeAllRanges(); sel.addRange(r);
          openMenu(a.getAttribute("data-atom"), "", a.getBoundingClientRect());
          const cur = options().find((o) => o.getAttribute("data-ref") === a.getAttribute("data-key") && o.getAttribute("data-sigil") === a.getAttribute("data-atom"));
          if (cur && !cur.hidden) cursorTo(cur);
        }
      };
      const onDenied = (e) => {
        if (!el.hasAttribute("data-saving")) return;
        el.removeAttribute("data-saving"); waiting = null;
        showError((e.detail && e.detail.why) || "That was not kept.");
        setStatus([], false);
      };
      box.addEventListener("keydown", onKey);
      box.addEventListener("beforeinput", onBefore);
      box.addEventListener("paste", onPaste);
      box.addEventListener("input", onInput);
      box.addEventListener("focus", onFocus);
      el.addEventListener("focusout", onOut);
      el.addEventListener("mousedown", onDown);
      doc.addEventListener("selectionchange", onSelect);
      doc.addEventListener("live:denied", onDenied);
      settle();
      return {
        update(next) {
          const prev = m; m = next || m;
          if (m.error) {
            waiting = null; el.removeAttribute("data-saving");
            showError(m.error); setStatus([], false);
            return;
          }
          const stored = tidyCanon(m.runs);
          if (stored === was) return;
          if (waiting !== null && stored === waiting) {
            // kept: what is shown is what is stored; say so, briefly
            was = stored; waiting = null; el.removeAttribute("data-saving");
            if (doc.activeElement !== box) draw(m.runs);
            setStatus([{ text: "Kept" }], true);
            clearTimeout(flash);
            flash = setTimeout(() => { if (doc.activeElement !== box) setStatus([], false); else settle(); }, 1400);
            return;
          }
          // someone else changed it: never over words not yet kept, focused or not
          const mine = clean(read());
          if (mine !== was && mine !== waiting) {
            was = stored; elsewhere = true;
            settle();
            return;
          }
          was = stored; waiting = null; el.removeAttribute("data-saving");
          draw(m.runs);
          void prev;
        },
        dispose() {
          box.removeEventListener("keydown", onKey);
          box.removeEventListener("beforeinput", onBefore);
          box.removeEventListener("paste", onPaste);
          box.removeEventListener("input", onInput);
          box.removeEventListener("focus", onFocus);
          el.removeEventListener("focusout", onOut);
          el.removeEventListener("mousedown", onDown);
          doc.removeEventListener("selectionchange", onSelect);
          doc.removeEventListener("live:denied", onDenied);
          clearTimeout(flash);
        },
      };
    };
    if (globalThis.Live && Live.registerRegion && !globalThis.__loomEditable) {
      globalThis.__loomEditable = true;
      Live.registerRegion("ui/editable", editableRegion);
    }

    // STEPS: a palette whose content the server replaces step by step. A new
    // step (data-step-at) clears the filter, puts the cursor on the first item
    // and says where it is. Closing the dialog presses its data-reset.
    const seen = new Map();
    const restep = () => doc.querySelectorAll("[data-step-at]").forEach((r) => {
      const id = r.id || r.getAttribute("data-step-of") || "steps";
      const at = r.getAttribute("data-step-at");
      if (seen.get(id) === at) return;
      const first = !seen.has(id);
      seen.set(id, at);
      if (first) return;
      const f = r.querySelector("input[data-filter]");
      if (f) { f.value = ""; f.dispatchEvent(new Event("input", { bubbles: true })); f.focus(); }
      const said = r.getAttribute("data-step-says");
      if (said) say(said);
    });
    if (globalThis.MutationObserver) {
      new MutationObserver(restep).observe(doc.documentElement,
        { childList: true, subtree: true, attributes: true, attributeFilter: ["data-step-at"] });
    }
    doc.addEventListener("close", (e) => {
      const r = e.target && e.target.querySelector && e.target.querySelector("[data-reset]");
      if (r) r.click();
    }, true);

    // GUIDED STEPS (ui.patterns.input/steps): a new step takes the focus to
    // its first control, and says where it is.
    const guides = new Map();
    const reguide = () => doc.querySelectorAll("[data-guide]").forEach((g) => {
      const at = g.getAttribute("data-guide-at");
      const was = guides.get(g.id);
      guides.set(g.id, at);
      // a form that has just opened, or moved on a step, takes the focus
      if (was === at) return;
      const here = g.querySelector("[data-guide-here]");
      const f = here && here.querySelector("input:not([type=hidden]),textarea,[contenteditable=true],[role=listbox],[data-part=segmented],button:not([disabled])");
      if (f) { f.focus(); if (f.select) try { f.select(); } catch (_e) {} }
      const s = g.querySelector("[data-guide-says]");
      if (s) say(s.textContent.trim());
    });
    if (globalThis.MutationObserver) {
      new MutationObserver(reguide).observe(doc.documentElement,
        { childList: true, subtree: true, attributes: true, attributeFilter: ["data-guide-at"] });
    }

    // ONCE: a press that sends something that cannot be sent twice (a new
    // thing) answers one press; the page's next patch of it lets it go.
    doc.addEventListener("click", (e) => {
      const b = e.target.closest && e.target.closest("[data-once]");
      if (!b) return;
      if (b.hasAttribute("data-pressed")) { e.preventDefault(); e.stopImmediatePropagation(); return; }
      b.setAttribute("data-pressed", "");
      b.setAttribute("aria-busy", "true");
      setTimeout(() => { if (b.isConnected) { b.removeAttribute("data-pressed"); b.removeAttribute("aria-busy"); } }, 4000);
    }, true);

    // DEADLINES (ui.patterns.activity/deadline): the ring and its words follow the
    // clock without the server; crossing a level is said aloud, once.
    const RING = 50.27;
    const spanWords = (ms) => {
      const m = Math.floor(ms / 60000), h = Math.floor(m / 60), d = Math.floor(h / 24);
      if (m < 1) return "less than a minute";
      if (m < 60) return m + " min";
      if (h < 24) return m % 60 === 0 ? h + " h" : h + " h " + (m % 60) + " min";
      return h % 24 === 0 ? d + " d" : d + " d " + (h % 24) + " h";
    };
    const tickDeadlines = () => doc.querySelectorAll("[data-deadline]").forEach((el) => {
      const due = +el.getAttribute("data-due"), from = +el.getAttribute("data-from"), now = Date.now();
      // a picture is a moment held still: it does not follow the clock
      if (!due || el.closest("[inert]")) return;
      const left = due - now, frac = left < 0 ? 1 : Math.max(0, left) / Math.max(1, due - from);
      const lvl = left < 0 ? "late" : frac <= 0.25 ? "quarter" : frac <= 0.5 ? "half" : "plenty";
      const words = left < 0 ? "late by " + spanWords(-left) : spanWords(left) + " left";
      const w = el.querySelector("[data-deadline-words]");
      if (w && w.textContent !== words) w.textContent = words;
      const c = el.querySelector("circle[data-left]");
      if (c) c.setAttribute("stroke-dashoffset", String(RING * (1 - (lvl === "late" ? 1 : frac))));
      const was = el.getAttribute("data-level");
      if (was !== lvl) {
        el.setAttribute("data-level", lvl);
        const label = (el.getAttribute("aria-label") || "").split(":")[0];
        say(label + ": " + words);
      }
      el.setAttribute("aria-label", (el.getAttribute("aria-label") || "Due").split(":")[0] + ": " + words);
    });
    if (!globalThis.__loomDeadlines) {
      globalThis.__loomDeadlines = true;
      setInterval(tickDeadlines, 1000);
    }

    // THE INBOX (ui.patterns.activity/inbox): E is Done, S is Later, on the row
    // the focus is in; the focus then goes to the next row, so a run of news
    // is cleared with the same key.
    doc.addEventListener("keydown", (e) => {
      if (e.metaKey || e.ctrlKey || e.altKey) return;
      const k = e.key.toLowerCase();
      if (k !== "e" && k !== "s" && k !== "j" && k !== "k") return;
      const t = e.target;
      if (t && (t.isContentEditable || /^(INPUT|TEXTAREA|SELECT)$/.test(t.tagName))) return;
      const row = t && t.closest && t.closest("[data-inbox-row]");
      if (!row) return;
      const rows = [...row.parentNode.querySelectorAll(":scope > [data-inbox-row]")];
      const i = rows.indexOf(row);
      if (k === "j" || k === "k") {
        const next = rows[i + (k === "j" ? 1 : -1)];
        if (next) { e.preventDefault(); e.stopPropagation(); (next.querySelector("[data-part=inbox-title]") || next).focus(); }
        return;
      }
      const b = row.querySelector(k === "e" ? "[data-inbox-done]" : "[data-inbox-later]");
      if (!b) return;
      e.preventDefault(); e.stopPropagation();
      const next = rows[i + 1] || rows[i - 1];
      b.click();
      say((k === "e" ? "Done: " : "Later: ") + ((row.querySelector("[data-part=inbox-title]") || row).textContent.trim()));
      if (next) setTimeout(() => { const f = next.isConnected ? next : null; (f && (f.querySelector("[data-part=inbox-title]") || f) || doc.body).focus(); }, 0);
    }, true);

    // SCRUBBING: a range that answers while it moves says its moment aloud
    doc.addEventListener("input", (e) => {
      const t = e.target;
      if (!(t && t.matches && t.matches("input[type=range][data-scrub]"))) return;
      const marks = [...doc.querySelectorAll("[data-moment]")];
      const m = marks.find((x) => x.getAttribute("data-moment") === t.value);
      if (m) say(m.getAttribute("aria-label") || m.textContent.trim());
    });
  }


  // ── universal cross-surface carry & drop (ui.patterns.drag) ──────────
  function bindUniversalCarry(doc) {
    if (doc.__loomUniversalCarry) return;
    doc.__loomUniversalCarry = true;

    const parseJson = (s, fb) => {
      if (!s) return fb;
      try { return JSON.parse(s); } catch { return fb; }
    };
    const splitTokens = (s) => (s || "").split(/\s+/).filter(Boolean);

    const readCarrier = (el) => {
      if (!el || !el.getAttribute) return null;
      const kind = el.getAttribute("data-carry-kind") || "";
      const id = el.getAttribute("data-carry-id") || "";
      if (!kind && !id) return null;
      return {
        kind,
        id,
        label: el.getAttribute("data-carry-label") || el.getAttribute("aria-label") || id || "Item",
        traits: splitTokens(el.getAttribute("data-carry-traits")),
        meta: parseJson(el.getAttribute("data-carry-meta"), {}),
      };
    };

    const readReceptor = (el) => {
      if (!el || !el.getAttribute) return null;
      const effect = el.getAttribute("data-receptor-effect") || "";
      if (!effect) return null;
      return {
        id: el.getAttribute("data-receptor-id") || effect,
        effect,
        accepts: splitTokens(el.getAttribute("data-receptor-accepts")),
        label: el.getAttribute("data-receptor-label") || el.getAttribute("aria-label") || effect,
        verb: el.getAttribute("data-receptor-verb") || "",
        tone: el.getAttribute("data-receptor-tone") || "accent",
        target: parseJson(el.getAttribute("data-receptor-target"), {}),
        spring: el.getAttribute("data-receptor-spring") || "",
      };
    };

    const defaultResolve = (carriers, receptor, mods) => {
      const list = Array.isArray(carriers) ? carriers : [carriers];
      const acc = receptor.accepts || [];
      const matchesOne = (c) => {
        if (!c || !receptor) return false;
        const selfId = receptor.target && receptor.target.id != null ? String(receptor.target.id) : null;
        const selfKind = receptor.target && receptor.target.kind ? String(receptor.target.kind) : c.kind;
        if (selfId && selfId === String(c.id) && selfKind === c.kind) return false;
        if (acc.includes("*")) return true;
        if (acc.includes(c.kind)) return true;
        return (c.traits || []).some((t) => acc.includes(t) || acc.includes("trait/" + t));
      };
      const accepted = list.filter(matchesOne);
      if (!accepted.length) return { ok: false, noop: false, reason: "", verb: "", tone: "neutral", count: 0, accepted: [] };
      const baseVerb = receptor.verb || ("Drop on " + (receptor.label || receptor.effect));
      const verb = accepted.length > 1 ? baseVerb + " (" + accepted.length + ")" : baseVerb;
      return { ok: true, noop: false, reason: null, verb, tone: receptor.tone || "accent", count: accepted.length, accepted, modifiers: mods || {} };
    };

    const resolve = (carriers, receptor, mods) => {
      if (typeof globalThis.__loomCarryResolve === "function") {
        try {
          const out = globalThis.__loomCarryResolve(carriers, receptor, mods || {});
          if (out && typeof out === "object") return out;
        } catch (err) {
          console.warn("[ui.carry] resolver error, using fallback:", err);
        }
      }
      return defaultResolve(carriers, receptor, mods);
    };

    const receptorsInScope = () => {
      const openDialogs = [...doc.querySelectorAll("dialog[open]")].filter((d) => !d.hasAttribute("data-carry-teleporter"));
      const scope = openDialogs.length ? openDialogs[openDialogs.length - 1] : doc;
      return [...scope.querySelectorAll("[data-receptor]")].filter((el) => {
        if (el.hasAttribute("data-carry-tray")) return true;
        const r = el.getBoundingClientRect();
        return r.width > 0 && r.height > 0;
      });
    };

    const isSelectedCarrier = (el) =>
      el.hasAttribute("data-carry-selected") ||
      el.getAttribute("aria-selected") === "true" ||
      !!el.querySelector("[data-carry-check]:checked");

    const selectedCarriers = (primaryEl) => {
      const primary = readCarrier(primaryEl);
      if (!primary) return [];
      if (!isSelectedCarrier(primaryEl)) return [primary];
      const all = [...doc.querySelectorAll("[data-carry-item]")].filter((n) => n !== primaryEl && isSelectedCarrier(n));
      const seen = new Set([primary.kind + ":" + primary.id]);
      const out = [primary];
      for (const n of all) {
        const c = readCarrier(n);
        if (!c) continue;
        const key = c.kind + ":" + c.id;
        if (!seen.has(key)) { seen.add(key); out.push(c); }
      }
      return out;
    };

    const announce = (msg) => {
      let live = doc.querySelector("[data-loom-live]");
      if (!live) {
        live = doc.createElement("div");
        live.setAttribute("data-loom-live", "");
        live.setAttribute("aria-live", "polite");
        live.setAttribute("aria-atomic", "true");
        live.style.cssText = "position:fixed;width:1px;height:1px;overflow:hidden;clip-path:inset(50%);white-space:nowrap";
        doc.body.appendChild(live);
      }
      live.textContent = "";
      requestAnimationFrame(() => { live.textContent = msg; });
    };

    const buildGhost = (el, rect, carriers) => {
      const wrap = doc.createElement("div");
      wrap.setAttribute("data-carry-ghost", "");
      wrap.setAttribute("aria-hidden", "true");
      const w = Math.min(Math.max(rect.width, 160), 320);
      Object.assign(wrap.style, {
        position: "fixed",
        left: rect.left + "px",
        top: rect.top + "px",
        width: w + "px",
        pointerEvents: "none",
        zIndex: "92",
        transformOrigin: "top left",
      });
      if (carriers.length > 1) {
        const card = doc.createElement("div");
        card.className = "loom-carry-stack-ghost";
        card.innerHTML =
          '<span class="loom-carry-stack-count">' + carriers.length + '</span>' +
          '<span class="loom-carry-stack-label"></span>';
        card.querySelector(".loom-carry-stack-label").textContent =
          carriers[0].label + " + " + (carriers.length - 1) + " more";
        wrap.appendChild(card);
      } else {
        const clone = el.cloneNode(true);
        clone.removeAttribute("id");
        clone.querySelectorAll("[id]").forEach((n) => n.removeAttribute("id"));
        clone.style.margin = "0";
        clone.style.width = "100%";
        clone.style.maxHeight = "120px";
        clone.style.overflow = "hidden";
        wrap.appendChild(clone);
      }
      doc.body.appendChild(wrap);
      return wrap;
    };

    let pillEl = null;
    const showPill = (text, tone, x, y, muted) => {
      if (!text) { hidePill(); return; }
      if (!pillEl) {
        pillEl = doc.createElement("div");
        pillEl.setAttribute("data-part", "carry-pill");
        pillEl.setAttribute("aria-hidden", "true");
        doc.body.appendChild(pillEl);
      }
      pillEl.textContent = text;
      pillEl.setAttribute("data-tone", muted ? "neutral" : (tone || "accent"));
      if (muted) pillEl.setAttribute("data-muted", ""); else pillEl.removeAttribute("data-muted");
      pillEl.style.left = Math.max(80, Math.min(window.innerWidth - 80, x)) + "px";
      pillEl.style.top = Math.max(36, y - 14) + "px";
      pillEl.hidden = false;
    };
    const hidePill = () => { if (pillEl) pillEl.hidden = true; };

    let active = null;
    let suppressClickUntil = 0;

    doc.addEventListener("click", (e) => {
      if (Date.now() < suppressClickUntil) {
        e.preventDefault();
        e.stopPropagation();
      }
    }, true);

    // Prevent browser native HTML5 ghost on our universal carriers so pointer carry stays crisp
    doc.addEventListener("dragstart", (e) => {
      if (e.target && e.target.closest && e.target.closest("[data-carry-item]")) {
        e.preventDefault();
      }
    });

    const clearSpring = (st) => {
      if (!st) return;
      if (st.springTimer) { clearTimeout(st.springTimer); st.springTimer = null; }
      if (st.springEl) { st.springEl.removeAttribute("data-springing"); st.springEl = null; }
    };

    const refreshReceptors = (st) => {
      const mods = { alt: !!st.alt, shift: !!st.shift };
      st.receptors = receptorsInScope();
      st.resMap = new WeakMap();
      for (const rEl of st.receptors) {
        if (st.el && (rEl === st.el || st.el.contains(rEl))) {
          rEl.removeAttribute("data-can-drop");
          rEl.removeAttribute("data-cannot-drop");
          continue;
        }
        const rec = readReceptor(rEl);
        const res = rec ? resolve(st.carriers, rec, mods) : { ok: false };
        st.resMap.set(rEl, { rec, res });
        if (res.ok) {
          rEl.setAttribute("data-can-drop", "");
          rEl.setAttribute("data-drop-tone", res.tone || "accent");
          rEl.removeAttribute("data-cannot-drop");
        } else {
          rEl.removeAttribute("data-can-drop");
          rEl.removeAttribute("data-drop-tone");
          rEl.setAttribute("data-cannot-drop", "");
        }
      }
      if (st.over) {
        const entry = st.resMap.get(st.over);
        if (entry && entry.res && (entry.res.ok || entry.res.reason)) {
          showPill(entry.res.verb || entry.res.reason, entry.res.tone, st.px, st.py, !entry.res.ok);
        } else {
          hidePill();
        }
      }
    };

    const setOver = (st, rEl) => {
      if (st.over === rEl) return;
      clearSpring(st);
      if (st.over) st.over.removeAttribute("data-over");
      st.over = rEl;
      if (!rEl) { hidePill(); return; }
      const entry = st.resMap.get(rEl);
      if (entry && entry.res && entry.res.ok) {
        rEl.setAttribute("data-over", "");
        showPill(entry.res.verb, entry.res.tone, st.px, st.py, false);
        if (st.touch && navigator.vibrate) navigator.vibrate(4);
      } else if (entry && entry.res && entry.res.reason) {
        showPill(entry.res.reason, "neutral", st.px, st.py, true);
      } else {
        hidePill();
      }
      // Spring-loaded hover navigation (Finder-style 650ms hold over Place/Tab)
      const springUrl = rEl.getAttribute("data-receptor-spring");
      if (springUrl && (!entry || !entry.rec || entry.rec.effect !== "pocket")) {
        st.springEl = rEl;
        rEl.setAttribute("data-springing", "");
        st.springTimer = setTimeout(() => {
          if (active !== st || st.over !== rEl) return;
          const carriers = st.carriers.slice();
          const rec = entry ? entry.rec : readReceptor(rEl);
          endCarry(st, false);
          doc.dispatchEvent(new CustomEvent("loom:carry-spring", {
            bubbles: true,
            detail: { carriers, url: springUrl, receptor: rec, el: rEl },
          }));
        }, 650);
      }
    };

    const lift = (st) => {
      st.lifted = true;
      st.el.setAttribute("data-lifted", "");
      doc.documentElement.setAttribute("data-carrying", st.carriers[0].kind || "item");
      doc.documentElement.setAttribute("data-carrying-count", String(st.carriers.length));
      if (!st.kb) {
        const r = st.el.getBoundingClientRect();
        st.ox = st.px - r.left;
        st.oy = st.py - r.top;
        st.ghost = buildGhost(st.el, r, st.carriers);
      }
      if (st.touch && navigator.vibrate) navigator.vibrate(8);
      refreshReceptors(st);
      doc.dispatchEvent(new CustomEvent("loom:carry-lift", {
        bubbles: true,
        detail: { carriers: st.carriers, el: st.el },
      }));
      const count = st.receptors.filter((r) => r.hasAttribute("data-can-drop")).length;
      announce("Lifted " + st.carriers[0].label + (st.carriers.length > 1 ? " and " + (st.carriers.length - 1) + " more" : "") + ". " + count + " drop targets available.");
    };

    const autoScrollStep = () => {
      if (!active || !active.lifted || active.kb) return;
      const edge = 56;
      const py = active.py, px = active.px;
      let dy = 0, dx = 0;
      if (py < edge) dy = -Math.round((edge - py) / 4);
      else if (py > window.innerHeight - edge) dy = Math.round((py - (window.innerHeight - edge)) / 4);
      if (px < edge) dx = -Math.round((edge - px) / 5);
      else if (px > window.innerWidth - edge) dx = Math.round((px - (window.innerWidth - edge)) / 5);
      if (dy || dx) window.scrollBy(dx, dy);
      active.raf = requestAnimationFrame(autoScrollStep);
    };

    const dispatchDrop = (carriers, receptor, resolution, modifiers, el, rEl) => {
      doc.dispatchEvent(new CustomEvent("loom:carry-drop", {
        bubbles: true,
        detail: { carriers, receptor, resolution, modifiers: modifiers || {}, carrierEl: el || null, receptorEl: rEl || null },
      }));
    };

    const endCarry = (st, commitDrop) => {
      if (!st) return;
      clearTimeout(st.touchTimer);
      clearSpring(st);
      if (st.raf) cancelAnimationFrame(st.raf);
      if (active === st) active = null;
      hidePill();
      doc.documentElement.removeAttribute("data-carrying");
      doc.documentElement.removeAttribute("data-carrying-count");
      if (st.el) st.el.removeAttribute("data-lifted");
      const overEl = st.over;
      const entry = overEl && st.resMap ? st.resMap.get(overEl) : null;
      const ok = !!(commitDrop && overEl && entry && entry.res && entry.res.ok);
      if (st.receptors) {
        for (const rEl of st.receptors) {
          rEl.removeAttribute("data-can-drop");
          rEl.removeAttribute("data-cannot-drop");
          rEl.removeAttribute("data-drop-tone");
          rEl.removeAttribute("data-over");
          rEl.removeAttribute("data-springing");
        }
      }
      if (st.ghost) {
        const g = st.ghost;
        g.style.transition = ok ? "opacity .14s ease, transform .14s ease" : "transform .18s cubic-bezier(.2,.8,.2,1), opacity .18s ease";
        g.style.opacity = "0";
        if (ok) g.style.transform = (g.style.transform || "") + " scale(0.92)";
        setTimeout(() => g.remove(), 200);
      }
      if (st.lifted) suppressClickUntil = Date.now() + 220;
      doc.dispatchEvent(new CustomEvent("loom:carry-end", {
        bubbles: true,
        detail: { carriers: st.carriers, ok },
      }));
      if (ok) {
        announce(entry.res.verb || ("Dropped on " + entry.rec.label));
        dispatchDrop(st.carriers, entry.rec, entry.res, { alt: !!st.alt, shift: !!st.shift }, st.el, overEl);
      } else if (st.lifted && commitDrop && entry && entry.res && entry.res.reason) {
        announce(entry.res.reason);
      }
    };

    const updatePointer = (st, x, y) => {
      st.px = x; st.py = y;
      if (st.ghost) {
        st.ghost.style.left = (x - Math.min(st.ox, 160)) + "px";
        st.ghost.style.top = (y - Math.min(st.oy, 40)) + "px";
      }
      const under = doc.elementFromPoint(x, y);
      // Bubble through nested [data-receptor] ancestors to pick the innermost one that accepts the carried item
      // (so dropping a Task onto a Calendar day containing an existing task pill lands cleanly on the Day!)
      let cand = under && under.closest ? under.closest("[data-receptor]") : null;
      let validEl = null;
      let fallbackReasonEl = null;
      while (cand) {
        if (!st.el || (cand !== st.el && !st.el.contains(cand))) {
          if (st.resMap && !st.resMap.has(cand)) {
            const rec = readReceptor(cand);
            const res = rec ? resolve(st.carriers, rec, { alt: !!st.alt, shift: !!st.shift }) : { ok: false };
            st.resMap.set(cand, { rec, res });
            if (res.ok) { cand.setAttribute("data-can-drop", ""); cand.setAttribute("data-drop-tone", res.tone || "accent"); }
          }
          const en = st.resMap ? st.resMap.get(cand) : null;
          if (en && en.res && en.res.ok) { validEl = cand; break; }
          if (!fallbackReasonEl && en && en.res && en.res.reason) fallbackReasonEl = cand;
        }
        cand = cand.parentElement && cand.parentElement.closest ? cand.parentElement.closest("[data-receptor]") : null;
      }
      setOver(st, validEl || fallbackReasonEl);
      if (validEl && pillEl && !pillEl.hidden) {
        pillEl.style.left = Math.max(80, Math.min(window.innerWidth - 80, x)) + "px";
        pillEl.style.top = Math.max(36, y - 16) + "px";
      }
    };

    const isInteractiveTarget = (t, item) => {
      if (!t || t === item) return false;
      if (t.closest && t.closest("[data-carry-handle]")) return false;
      return !!(t.closest && t.closest("input,textarea,select,button,[contenteditable='true'],[data-sm-editable],[data-no-carry]"));
    };

    doc.addEventListener("pointerdown", (e) => {
      if (e.button !== 0 || active) return;
      const item = e.target && e.target.closest ? e.target.closest("[data-carry-item]") : null;
      if (!item) return;
      if (isInteractiveTarget(e.target, item)) return;
      const carriers = selectedCarriers(item);
      if (!carriers.length) return;
      const touch = e.pointerType === "touch";
      active = {
        el: item,
        carriers,
        id: e.pointerId,
        touch,
        kb: false,
        lifted: false,
        x0: e.clientX,
        y0: e.clientY,
        px: e.clientX,
        py: e.clientY,
        alt: e.altKey,
        shift: e.shiftKey,
        over: null,
        receptors: [],
        resMap: null,
      };
      if (touch) {
        active.touchTimer = setTimeout(() => {
          if (active && !active.lifted) {
            lift(active);
            active.raf = requestAnimationFrame(autoScrollStep);
          }
        }, 250);
      }
    });

    doc.addEventListener("pointermove", (e) => {
      const st = active;
      if (!st || st.kb || e.pointerId !== st.id) return;
      st.alt = e.altKey;
      st.shift = e.shiftKey;
      if (!st.lifted) {
        const dist = Math.hypot(e.clientX - st.x0, e.clientY - st.y0);
        if (st.touch) {
          if (dist > 8) { clearTimeout(st.touchTimer); active = null; }
          return;
        }
        if (dist < 6) return;
        st.px = e.clientX; st.py = e.clientY;
        lift(st);
        st.raf = requestAnimationFrame(autoScrollStep);
      }
      e.preventDefault();
      updatePointer(st, e.clientX, e.clientY);
    }, { passive: false });

    doc.addEventListener("pointerup", (e) => {
      if (!active || active.kb || e.pointerId !== active.id) return;
      const st = active;
      if (st.lifted) updatePointer(st, e.clientX, e.clientY);
      endCarry(st, true);
    });

    doc.addEventListener("pointercancel", (e) => {
      if (!active || active.kb || e.pointerId !== active.id) return;
      endCarry(active, false);
    });

    // Live Alt modifier toggling mid-drag (move <-> copy/link)
    const onModKey = (e) => {
      if (!active || !active.lifted) return;
      if (e.key === "Alt" || e.key === "Shift") {
        active.alt = e.altKey;
        active.shift = e.shiftKey;
        refreshReceptors(active);
      }
    };
    doc.addEventListener("keydown", onModKey);
    doc.addEventListener("keyup", onModKey);
    // Survive LiveView DOM patches mid-drag without losing receptor affordance lighting!
    const onLivePatch = () => {
      if (active && active.lifted) {
        refreshReceptors(active);
        if (!active.kb) updatePointer(active, active.px, active.py);
      }
    };
    doc.addEventListener("live:mount", onLivePatch);
    doc.addEventListener("live:patch", onLivePatch);

    // Keyboard carrying: Escape cancels, `m` opens Teleporter, Space on handle lifts in keyboard mode
    doc.addEventListener("keydown", (e) => {
      if (active && active.lifted) {
        if (e.key === "Escape") {
          e.preventDefault();
          endCarry(active, false);
          return;
        }
        if (active.kb) {
          const valid = active.receptors.filter((r) => r.hasAttribute("data-can-drop"));
          if (e.key === "ArrowRight" || e.key === "ArrowDown" || e.key === "Tab") {
            e.preventDefault();
            if (!valid.length) return;
            const i = valid.indexOf(active.over);
            const nxt = valid[(i + 1) % valid.length];
            const r = nxt.getBoundingClientRect();
            active.px = r.left + r.width / 2; active.py = r.top;
            setOver(active, nxt);
            nxt.scrollIntoView && nxt.scrollIntoView({ block: "nearest", inline: "nearest" });
            const en = active.resMap.get(nxt);
            announce(en && en.res ? en.res.verb : (nxt.getAttribute("data-receptor-label") || "Target"));
            return;
          }
          if (e.key === "ArrowLeft" || e.key === "ArrowUp") {
            e.preventDefault();
            if (!valid.length) return;
            const i = valid.indexOf(active.over);
            const nxt = valid[(i <= 0 ? valid.length - 1 : i - 1)];
            const r = nxt.getBoundingClientRect();
            active.px = r.left + r.width / 2; active.py = r.top;
            setOver(active, nxt);
            nxt.scrollIntoView && nxt.scrollIntoView({ block: "nearest", inline: "nearest" });
            const en = active.resMap.get(nxt);
            announce(en && en.res ? en.res.verb : (nxt.getAttribute("data-receptor-label") || "Target"));
            return;
          }
          if (e.key === "Enter" || e.key === " ") {
            e.preventDefault();
            endCarry(active, true);
            return;
          }
        }
        return;
      }

      if (e.metaKey || e.ctrlKey || e.altKey) return;
      const t = e.target;
      if (t && (t.isContentEditable || /^(INPUT|TEXTAREA|SELECT)$/.test(t.tagName))) return;

      // Press `m` on any focused carrier -> open Keyboard Teleporter palette
      if (e.key === "m" || e.key === "M") {
        const item = t && t.closest ? t.closest("[data-carry-item]") : null;
        if (!item) return;
        const carriers = selectedCarriers(item);
        if (!carriers.length) return;
        e.preventDefault();
        doc.dispatchEvent(new CustomEvent("loom:carry-teleport", {
          bubbles: true,
          detail: { carriers, el: item, receptors: receptorsInScope().map((rEl) => ({ el: rEl, receptor: readReceptor(rEl) })) },
        }));
        return;
      }

      // Press Space on a [data-carry-handle] -> lift in keyboard carry mode
      if (e.key === " " && t && t.closest && t.closest("[data-carry-handle]")) {
        const item = t.closest("[data-carry-item]");
        if (!item) return;
        const carriers = selectedCarriers(item);
        if (!carriers.length) return;
        e.preventDefault();
        active = { el: item, carriers, kb: true, lifted: false, alt: false, shift: false, px: 0, py: 0, over: null, receptors: [], resMap: null };
        lift(active);
        const firstValid = active.receptors.find((r) => r.hasAttribute("data-can-drop"));
        if (firstValid) {
          const r = firstValid.getBoundingClientRect();
          active.px = r.left + r.width / 2; active.py = r.top;
          setOver(active, firstValid);
        }
      }
    });

    // Native OS external drag-in (files, URLs, text)
    let extDepth = 0;
    const isExternalDrag = (e) => {
      const dt = e.dataTransfer;
      if (!dt || !dt.types) return false;
      const ts = [...dt.types];
      return ts.includes("Files") || ts.includes("text/uri-list") || ts.includes("text/plain");
    };
    const clearExternal = () => {
      extDepth = 0;
      doc.documentElement.removeAttribute("data-carrying-external");
      doc.querySelectorAll("[data-receptor][data-can-drop]").forEach((r) => {
        r.removeAttribute("data-can-drop");
        r.removeAttribute("data-over");
      });
    };
    doc.addEventListener("dragenter", (e) => {
      if (active || !isExternalDrag(e)) return;
      extDepth++;
      if (extDepth === 1) {
        doc.documentElement.setAttribute("data-carrying-external", "1");
        for (const rEl of receptorsInScope()) {
          const acc = splitTokens(rEl.getAttribute("data-receptor-accepts"));
          if (acc.includes("external") || acc.includes("external-file") || acc.includes("external-url") || acc.includes("external-text")) {
            rEl.setAttribute("data-can-drop", "");
          }
        }
      }
    });
    doc.addEventListener("dragover", (e) => {
      if (active || !isExternalDrag(e)) return;
      const rEl = e.target && e.target.closest ? e.target.closest("[data-receptor][data-can-drop]") : null;
      doc.querySelectorAll("[data-receptor][data-over]").forEach((x) => { if (x !== rEl) x.removeAttribute("data-over"); });
      if (rEl) {
        e.preventDefault();
        if (e.dataTransfer) e.dataTransfer.dropEffect = "copy";
        rEl.setAttribute("data-over", "");
      }
    });
    doc.addEventListener("dragleave", (e) => {
      if (active || extDepth <= 0) return;
      extDepth--;
      if (extDepth <= 0) clearExternal();
    });
    doc.addEventListener("drop", (e) => {
      if (active || extDepth <= 0) return;
      const rEl = e.target && e.target.closest ? e.target.closest("[data-receptor][data-can-drop]") : null;
      const dt = e.dataTransfer;
      clearExternal();
      if (!rEl || !dt) return;
      e.preventDefault();
      const files = dt.files ? [...dt.files] : [];
      const url = dt.getData("text/uri-list") || "";
      const text = dt.getData("text/plain") || "";
      doc.dispatchEvent(new CustomEvent("loom:carry-external-drop", {
        bubbles: true,
        detail: { receptor: readReceptor(rEl), receptorEl: rEl, files, url, text },
      }));
    });

    global.LoomFoldCarry = { readCarrier, readReceptor, receptorsInScope, selectedCarriers, resolve, dispatchDrop };
  }

  global.LoomFold = { core, bind, bindMotifs, bindUniversalCarry };
  if (typeof document !== "undefined") { bind(document); bindUniversalCarry(document); }
})(typeof globalThis !== "undefined" ? globalThis : this);
