// Shared DOM operations for the Enchant WASM and portable transports.
window.EnchantDOMPatch = function(root, op, idx, path, a, b) {
  const walkPath = (path) => {
    let n = root.firstChild || root;
    if (!path) return n;
    for (const seg of path.split(".")) {
      if (!n || seg === "") break;
      n = n.childNodes[Number(seg)];
    }
    return n;
  };
  const parseFrag = (html, parent) => {
    const range = document.createRange();
    range.selectNodeContents(parent);
    return range.createContextualFragment(html);
  };
  const findKeyed = (parent, key) => {
    for (let i = 0; i < parent.childNodes.length; i++) {
      const c = parent.childNodes[i];
      if (c.nodeType === 1 && c.getAttribute("data-key") === key) return c;
    }
    return null;
  };

  const el = walkPath(path);
  if (!el) return false;
  // A local keystroke may be newer than the server echo. Retain it until
  // acknowledged, while applying external changes to an otherwise clean field.
  const updateValue = (field, oldValue, value) => {
    if (field.value === value || (document.activeElement === field && field.value !== oldValue)) return;
    const start = field.selectionStart, end = field.selectionEnd, top = field.scrollTop;
    field.value = value;
    if (start != null) field.setSelectionRange(start, end);
    field.scrollTop = top;
  };
  if (op === 1) {
    const textarea = el.tagName === "TEXTAREA" ? el : el.parentElement?.tagName === "TEXTAREA" ? el.parentElement : null;
    if (textarea) updateValue(textarea, textarea.defaultValue, a);
    if (el.textContent !== a) el.textContent = a;
  }
  else if (op === 2 && el.setAttribute) {
    if (a === "value" && "value" in el) updateValue(el, el.getAttribute(a) || "", b);
    el.setAttribute(a, b);
  }
  else if (op === 3 && el.removeAttribute) el.removeAttribute(a);
  else if (op === 4 && el.parentNode) { const f = parseFrag(a, el.parentNode); if (f) el.parentNode.replaceChild(f, el); }
  else if (op === 5) { const f = parseFrag(b, el); if (f) el.insertBefore(f, el.childNodes[idx] || null); }
  else if (op === 6) { const c = findKeyed(el, a); if (!c) return false; el.removeChild(c); }
  else if (op === 7) { const c = findKeyed(el, a); if (!c) return false; { const before = Array.from(el.childNodes).filter(n => n !== c)[idx] || null; if (el.moveBefore && c.isConnected) el.moveBefore(c, before); else el.insertBefore(c, before); } }
  else if (op === 11 && el.focus) el.focus();
  return true;
};

// Enchant Browser WASM Syscall ABI (Fixed Host Trampoline — Zero App Logic)
// Exposes 6 raw syscalls to `enchant-browser.wasm` (`ec_dom_op`, `ec_ws_send_bin`,
// `ec_storage_put`, `ec_storage_get`, `ec_now_ms`, `ec_log`) and forwards DOM
// events + binary WebSocket ETF frames directly into pure Enchant in WASM.
(async function () {
  "use strict";
  const portable = document.currentScript?.hasAttribute("data-patches-only");
  const dec = new TextDecoder(), enc = new TextEncoder();
  let mem, ex, ws = null, manualOffline = false, wasmReady = false;
  let reconnectMs = 500, reconnectTimer = null;
  let root = document.getElementById("ec-live-root") || document.getElementById("live-root") || document.body;
  const queuedFires = [];

  // ── Live Region Lifecycle & Legacy `window.Live` Compatibility Bridge ────
  // Preserves `Live.connect`, `Live.registerRegion`, `Live.syncRegions`,
  // `Live.root`, `Live.ws`, and `Live.render` synchronously before any `await`
  // so Loom shells, Omega editors (`ui.edit.internal.editor`), and app region drivers
  // (`machine.live-doc`, etc.) mount with 0 JS errors over the WASM transport.
  const regionFactories = new Map(), regionInstances = new Map();

  const renderHiccup = (node) => {
    if (node == null || node === false) return document.createTextNode("");
    if (typeof node === "string" || typeof node === "number" || typeof node === "boolean") {
      return document.createTextNode(String(node));
    }
    if (!Array.isArray(node) || node.length === 0) return document.createTextNode("");
    const el = document.createElement(String(node[0]));
    let start = 1;
    if (node.length > 1 && node[1] && typeof node[1] === "object" && !Array.isArray(node[1])) {
      start = 2;
      for (const [k, v] of Object.entries(node[1])) {
        if (v == null || v === false) continue;
        if (k === "live/region") el.setAttribute("data-live-region", typeof v === "string" ? v : JSON.stringify(v));
        else if (k === "key") el.setAttribute("data-key", String(v));
        else if (k.startsWith("on-")) el.setAttribute("data-ev-" + k.slice(3), typeof v === "string" ? v : JSON.stringify(v));
        else if (v === true) el.setAttribute(k, "");
        else el.setAttribute(k, String(v));
      }
    }
    for (let i = start; i < node.length; i++) {
      const c = node[i];
      if (Array.isArray(c) && c.length > 0 && typeof c[0] !== "string") {
        for (const sub of c) el.appendChild(renderHiccup(sub));
      } else {
        el.appendChild(renderHiccup(c));
      }
    }
    return el;
  };

  const regionSpec = (el) => {
    try { return JSON.parse(el.getAttribute("data-live-region")); }
    catch (_) { return null; }
  };
  const regionNodes = (target) => {
    if (!target || !target.querySelectorAll) return [];
    const list = [];
    if (target.matches && target.matches("[data-live-region]")) list.push(target);
    for (const el of target.querySelectorAll("[data-live-region]")) list.push(el);
    return list;
  };
  const disposeRegion = (el) => {
    const inst = regionInstances.get(el);
    if (inst) {
      regionInstances.delete(el);
      try { inst.driver && inst.driver.dispose && inst.driver.dispose(); } catch (_) {}
    }
  };
  const dispatchEvent = (kind, term, val) => {
    if (portable) {
      if (Live.ws?.readyState === WebSocket.OPEN) Live.ws.send(JSON.stringify({kind: "region", term, value: val}));
      return;
    }
    const t = typeof term === "string" ? term : JSON.stringify(term);
    const v = val == null ? "" : (typeof val === "string" ? val : JSON.stringify(val));
    if (wasmReady && ex) {
      fire(kind, t, v);
    } else {
      queuedFires.push([kind, t, v]);
    }
  };
  const syncRegions = (targetRoot) => {
    const scope = targetRoot || root;
    for (const [el, inst] of [...regionInstances.entries()]) {
      if (!el.isConnected || !regionFactories.has(inst.kind)) disposeRegion(el);
    }
    for (const el of regionNodes(scope)) {
      const raw = el.getAttribute("data-live-region");
      const spec = regionSpec(el);
      const factory = spec && regionFactories.get(spec.kind);
      if (!factory) continue;
      const existing = regionInstances.get(el);
      if (existing) {
        if (existing.kind === spec.kind && existing.id === spec.id) {
          if (existing.raw !== raw) {
            existing.raw = raw;
            try { existing.driver && existing.driver.update && existing.driver.update(spec.model); } catch (_) {}
          }
          continue;
        }
        disposeRegion(el);
      }
      const inst = { kind: spec.kind, id: spec.id, factory, raw };
      regionInstances.set(el, inst);
      try {
        inst.driver = factory(el, spec.model, {
          dispatch(term, data) { dispatchEvent("event", term, data); },
          settle() {
            if (Live.ws?.readyState === WebSocket.OPEN) return Promise.resolve();
            return Promise.reject(Error("Reconnect with current Live tools before sharing."));
          },
          render: renderHiccup,
        });
      } catch (err) {
        regionInstances.delete(el);
        console.error("Live region mount failed:", spec.kind, err);
      }
    }
  };
  const registerRegion = (kind, factory) => {
    if (typeof kind !== "string" || typeof factory !== "function") {
      throw Error("Invalid Live region driver");
    }
    if (regionFactories.has(kind)) {
      // Allow safe idempotent re-registration if hot-reloading, or dispose previous
      for (const [el, inst] of [...regionInstances.entries()]) {
        if (inst.kind === kind) disposeRegion(el);
      }
    }
    regionFactories.set(kind, factory);
    if (Live.root) syncRegions(Live.root);
    let active = true;
    return function () {
      if (!active) return;
      active = false;
      if (regionFactories.get(kind) === factory) regionFactories.delete(kind);
      for (const [el, inst] of [...regionInstances.entries()]) {
        if (inst.factory === factory) disposeRegion(el);
      }
    };
  };

  const Live = window.Live || {};
  Live.root = root;
  Live.ws = ws;
  Live.render = renderHiccup;
  Live.registerRegion = registerRegion;
  Live.syncRegions = syncRegions;
  Live.connect = function (opts) {
    if (opts && opts.root) {
      root = opts.root;
      Live.root = root;
    }
    if (root && root.childNodes && root.childNodes.length > 0) {
      document.documentElement.setAttribute("data-mounted", "1");
    }
    syncRegions(Live.root);
    return Live;
  };
  window.Live = Live;
  if (portable) { syncRegions(root); return; }

  const str = (p, l) => dec.decode(new Uint8Array(mem.buffer, p, l));
  const bytes = (p, l) => new Uint8Array(mem.buffer, p, l).slice();
  const withBuf = (u8, fn) => {
    const p = ex.ec_alloc(u8.length);
    new Uint8Array(mem.buffer, p, u8.length).set(u8);
    try { return fn(p, u8.length); } finally { ex.ec_free(p, u8.length); }
  };
  const imports = {
    env: {
      ec_dom_op(op, idx, pp, pl, ap, al, bp, bl) {
        const path = str(pp, pl), a = str(ap, al), b = str(bp, bl);
        if (op === 8) {
          root.innerHTML = a;
          document.documentElement.setAttribute("data-mounted", "1");
          syncRegions(root);
          return;
        }
        if (op === 9) {
          let st = document.getElementById("ec-live-style") || document.getElementById("live-style");
          if (!st) { st = document.createElement("style"); st.id = "ec-live-style"; document.head.appendChild(st); }
          st.textContent = a;
          return;
        }
        if (op === 10) {
          if (a && (location.pathname + location.search) !== a) history.pushState(null, "", a);
          return;
        }
        if (op === 12) {
          if (a === "live:state") {
            const up = b === "true" || b === "1";
            document.documentElement.setAttribute("data-live", up ? "1" : "0");
            document.dispatchEvent(new CustomEvent(a, { detail: { up } }));
            return;
          }
          if (a === "live:mount" || a === "live:patch") {
            syncRegions(root);
            document.dispatchEvent(new CustomEvent(a, { detail: { root, count: Number(b) || 0 } }));
            return;
          }
          if (a === "live:denied") {
            document.dispatchEvent(new CustomEvent(a, { detail: { why: b } }));
            return;
          }
          document.dispatchEvent(new CustomEvent(a, { detail: b }));
          return;
        }
        window.EnchantDOMPatch(root, op, idx, path, a, b);
      },
      ec_ws_send_bin(p, l) { if (ws && ws.readyState === 1) ws.send(bytes(p, l)); },
      ec_storage_put(kp, kl, vp, vl) {
        try {
          const raw = bytes(vp, vl);
          let bin = ""; for (let i = 0; i < raw.length; i++) bin += String.fromCharCode(raw[i]);
          localStorage.setItem("ec:" + str(kp, kl), btoa(bin));
        } catch (_) {}
      },
      ec_storage_get(kp, kl, op, cap) {
        try {
          const v = localStorage.getItem("ec:" + str(kp, kl));
          if (v == null) return -1;
          const bin = atob(v);
          if (bin.length > cap) return bin.length;
          const out = new Uint8Array(mem.buffer, op, bin.length);
          for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
          return bin.length;
        } catch (_) { return -1; }
      },
      ec_now_ms() { return performance.now(); },
      ec_log(p, l) { console.log(str(p, l)); }
    }
  };

  const legacyLiveRoot = root.id === "live-root" && !root.dataset.ecBoot;
  const wasmUrl = root.dataset.ecWasm || "/__ec/enchant-browser.wasm";
  const bootUrl = root.dataset.ecBoot || (legacyLiveRoot ? "/__ec/live-boot.ec" : "/__ec/app.ec");
  const wsPath  = root.dataset.ecWs   || "/__ec/ws";

  async function readInlineBytes(selector) {
    const el = document.getElementById(selector.slice(1));
    if (!el) throw new Error("Missing inline asset element: " + selector);
    const encMode = el.dataset.encoding || "utf8";
    if (encMode === "utf8") return enc.encode(el.textContent || "");
    const bin = atob((el.textContent || "").trim());
    const raw = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) raw[i] = bin.charCodeAt(i);
    if (encMode === "gzip-base64") {
      const ds = new DecompressionStream("gzip");
      const out = await new Response(new Blob([raw]).stream().pipeThrough(ds)).arrayBuffer();
      return new Uint8Array(out);
    }
    return raw;
  }

  let instance;
  try {
    if (wasmUrl.startsWith("#")) {
      const wasmBytes = await readInlineBytes(wasmUrl);
      const res = await WebAssembly.instantiate(wasmBytes, imports);
      instance = res.instance;
    } else {
      const wasmRes = await fetch(wasmUrl);
      if (!wasmRes.ok) return;
      try {
        const res = await WebAssembly.instantiateStreaming(wasmRes.clone(), imports);
        instance = res.instance;
      } catch (_) {
        const wasmBytes = await wasmRes.arrayBuffer();
        const res = await WebAssembly.instantiate(wasmBytes, imports);
        instance = res.instance;
      }
    }
  } catch (err) {
    console.error("enchant-wasm fetch/instantiate failed:", err);
    return;
  }
  ex = instance.exports; mem = ex.memory;
  let bootBytes, isEcimg = bootUrl.endsWith(".ecimg");
  if (bootUrl.startsWith("#")) {
    const el = document.getElementById(bootUrl.slice(1));
    if (el && el.dataset.format === "ecimg") isEcimg = true;
    bootBytes = await readInlineBytes(bootUrl);
  } else {
    const bootRes = await fetch(bootUrl);
    if (!bootRes.ok) return;
    bootBytes = new Uint8Array(await bootRes.arrayBuffer());
  }
  const rc = isEcimg
    ? withBuf(bootBytes, (p, l) => ex.ec_boot_ecimg(p, l))
    : withBuf(bootBytes, (p, l) => ex.ec_boot_source(p, l));
  if (rc !== 0) { console.error("enchant-wasm boot failed:", str(ex.ec_res_ptr(), ex.ec_res_len())); return; }
  wasmReady = true;

  const fire = (kind, term, val) =>
    withBuf(enc.encode(kind), (kp, kl) =>
      withBuf(enc.encode(term), (tp, tl) =>
        withBuf(enc.encode(val == null ? "" : String(val)), (vp, vl) =>
          ex.ec_on_dom_event(kp, kl, tp, tl, vp, vl))));

  const serializeForm = (form) => {
    const fd = new FormData(form);
    const params = new URLSearchParams();
    for (const [k, v] of fd.entries()) params.append(k, String(v));
    return params.toString();
  };

  // An inline editor owns its DOM during composition, selection and local undo.
  // Restore the rendered children before Enchant diffs the committed value.
  const editing = new WeakMap();
  const editable = target => target?.closest?.('[contenteditable="plaintext-only"][data-ev-commit]');
  document.addEventListener("focus", e => {
    const el = editable(e.target);
    if (!el) return;
    const empty = el.hasAttribute("data-empty");
    editing.set(el, {children: Array.from(el.childNodes, n => n.cloneNode(true)),
                     value: empty ? "" : el.textContent});
    if (empty) el.replaceChildren();
    // Give the final caret its own line box. Otherwise Chromium borrows
    // the last LF as a placeholder and appends another on paste/Enter.
    if (el.getAttribute("aria-multiline") === "true") el.append(document.createElement("br"));
  }, true);
  document.addEventListener("live:reveal", e => {
    const node = document.getElementById(e.detail);
    if (node && root.contains(node)) node.scrollIntoView({block:"nearest",inline:"nearest"});
  });
  document.addEventListener("live:focus", e => {
    queueMicrotask(() => {
      const field = document.getElementById(e.detail);
      if (!field || !root.contains(field)) return;
      field.focus({preventScroll:true});
      if (field.isContentEditable) getSelection()?.collapse(field, 0);
      field.scrollIntoView({block:"nearest",inline:"nearest"});
    });
  });
  const offsetIn = (field, node, offset) => {
    if (!node || !field.contains(node)) return 0;
    const r = document.createRange();
    r.selectNodeContents(field);
    r.setEnd(node, offset);
    return Array.from(r.toString()).length;
  };
  document.addEventListener("mousedown", e => {
    const field = e.target.closest("[data-ev-locate]");
    if (!field || !e.altKey) return;
    const at = document.caretPositionFromPoint?.(e.clientX,e.clientY);
    if (!at) return;
    e.preventDefault();
    const position = offsetIn(field,at.offsetNode,at.offset);
    field.blur();
    fire("locate",field.dataset.evLocate,position);
  });
  document.addEventListener("keydown", e => {
    const el = editable(e.target);
    if (e.isComposing || e.keyCode === 229) return;
    if (!e.ctrlKey && !e.metaKey && !e.altKey && !e.shiftKey &&
        (e.key === "ArrowDown" || e.key === "ArrowUp")) {
      const list = e.target.closest("[data-arrow-list]");
      if (list && root.contains(list)) {
        const items = [...list.querySelectorAll("input,button:not(:disabled)")];
        const i = items.indexOf(e.target);
        if (i >= 0) {
          e.preventDefault();
          items[(i + (e.key === "ArrowUp" ? -1 : 1) + items.length) % items.length].focus();
          return;
        }
      }
    }
    if (el && !e.ctrlKey && !e.metaKey && !e.altKey && !e.shiftKey) {
      const row = el.closest("[data-ev-split]");
      const session = editing.get(el);
      const removable = row?.closest("[data-ev-remove]");
      if (removable && session && !el.textContent && e.key === "Backspace") {
        e.preventDefault();
        session.cancel = true;
        el.blur();
        fire("remove",removable.dataset.evRemove,"");
        return;
      }
      if (row && session && (e.key === "Enter" || (e.key === "/" && !el.textContent))) {
        e.preventDefault();
        const selection = getSelection(), range = selection?.rangeCount && selection.getRangeAt(0);
        const a = range ? offsetIn(el,range.startContainer,range.startOffset) : 0;
        const b = range ? offsetIn(el,range.endContainer,range.endOffset) : a;
        session.cancel = true;
        const chars = Array.from(el.textContent);
        el.blur();
        if (e.key === "/") fire("menu",row.dataset.evSplit,"");
        else fire("split",row.dataset.evSplit,a+"\n"+chars.slice(0,a).concat(chars.slice(b)).join(""));
        return;
      }
    }
    if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === "k") {
      const palette = root.querySelector("[data-ev-palette]")?.dataset.evPalette;
      if (!palette) return;
      e.preventDefault();
      el?.blur();
      fire("palette",palette,"");
      return;
    }
    if (!el) {
      const escape = e.key === "Escape" && root.querySelector("[data-ev-escape]");
      if (escape) { e.preventDefault(); fire("keydown",escape.dataset.evEscape,""); return; }
      if (!(e.ctrlKey || e.metaKey) || e.altKey || e.target.isContentEditable ||
          e.target.matches?.("input,textarea,select")) return;
      const key = e.key.toLowerCase();
      if (key !== "z" && key !== "y") return;
      const attr = key === "y" || e.shiftKey ? "data-ev-redo" : "data-ev-undo";
      const term = e.target.closest?.("[" + attr + "]")?.getAttribute(attr)
        || (e.target === document.body && root.querySelector("[" + attr + "]")?.getAttribute(attr));
      if (term) { e.preventDefault(); fire("keydown", term, ""); }
      return;
    }
    if (e.key === "Escape" || (e.key === "Enter" &&
        (e.ctrlKey || e.metaKey || el.getAttribute("aria-multiline") !== "true"))) {
      e.preventDefault();
      if (e.key === "Escape" && editing.has(el)) editing.get(el).cancel = true;
      el.blur();
    }
  });
  document.addEventListener("blur", e => {
    const el = editable(e.target), session = editing.get(el);
    if (!session) return;
    editing.delete(el);
    let value = el.textContent;
    // Blink may replace the trailing BR with a separate caret-only LF
    // when a multiline paste ends in a line break.
    if (value.endsWith("\n\n") && el.lastChild?.data === "\n")
      value = value.slice(0, -1);
    if (el.getAttribute("aria-multiline") !== "true")
      value = value.replace(/[\r\n]+/g, " ");
    el.replaceChildren(...session.children);
    if (!session.cancel && value !== session.value && el.isConnected)
      fire("commit", el.getAttribute("data-ev-commit"), value);
  }, true);

  document.addEventListener("click", (e) => {
    const download = e.target.closest("[data-download-text]");
    if (download && e.isTrusted) {
      const source = document.getElementById(download.getAttribute("data-download-text"));
      if (!source) return;
      const text = source.querySelector("[data-empty]") ? "" : source.textContent;
      const url = URL.createObjectURL(new Blob([text], {type:"text/plain;charset=utf-8"}));
      const link = document.createElement("a");
      link.href = url;
      link.download = download.getAttribute("download") || "copy.txt";
      link.click();
      setTimeout(() => URL.revokeObjectURL(url), 1000);
      return;
    }
    const nav = e.target.closest("[data-ev-navigate]");
    if (nav) {
      e.preventDefault();
      const target = nav.getAttribute("data-ev-navigate") || nav.getAttribute("href") || "/";
      fire("navigate", target, target);
      return;
    }
    const intent = e.target.closest("[data-ev-intent]");
    if (intent && intent.tagName !== "FORM") {
      fire("intent", intent.getAttribute("data-ev-intent"), "value" in intent ? intent.value : intent.textContent);
      return;
    }
    const el = e.target.closest("[data-ev-click],[data-ec-click]");
    if (!el) {
      const a = e.target.closest && e.target.closest("a[href]");
      if (a && root.contains(a) && wasmReady && ws && ws.readyState === 1 &&
          !e.defaultPrevented && !e.metaKey && !e.ctrlKey && !e.shiftKey && !e.altKey && e.button === 0 &&
          !a.hasAttribute("download") &&
          !a.closest("[data-live-await-region],[data-live-await-regions]") &&
          (a.getAttribute("target") || "") === "") {
        const href = a.getAttribute("href") || "";
        if (href.indexOf("/") === 0 && href.indexOf("//") !== 0 && href.indexOf("#") < 0) {
          e.preventDefault();
          e.stopImmediatePropagation();
          fire("navigate", href, href);
        }
      }
      return;
    }
    const term = el.getAttribute("data-ev-click") || el.getAttribute("data-ec-click");
    if (term === "toggle-offline") {
      manualOffline = !manualOffline;
      if (manualOffline) { if (ws) ws.close(); } else { connectWs(); }
      return;
    }
    fire("click", term, "value" in el ? el.value : el.textContent);
  });
  document.addEventListener("input", (e) => {
    const el = e.target.closest("[data-ev-input]");
    if (el) fire("input", el.getAttribute("data-ev-input"), el.value);
  });
  document.addEventListener("change", (e) => {
    const el = e.target.closest("[data-ev-change],[data-ec-lens]");
    if (el) fire(el.hasAttribute("data-ec-lens") ? "putback" : "change",
                 el.getAttribute("data-ec-lens") || el.getAttribute("data-ev-change"),
                 "value" in el ? el.value : el.textContent);
  });
  document.addEventListener("blur", (e) => {
    const el = e.target && e.target.closest && e.target.closest("[data-ec-lens]");
    if (el) fire("putback", el.getAttribute("data-ec-lens"), "value" in el ? el.value : el.textContent);
  }, true);
  document.addEventListener("submit", (e) => {
    const form = e.target.closest("form[data-ev-submit],form[data-ev-intent]");
    if (!form) return;
    e.preventDefault();
    if (form.hasAttribute("data-ev-intent")) fire("intent", form.getAttribute("data-ev-intent"), serializeForm(form));
    else fire("submit", form.getAttribute("data-ev-submit"), serializeForm(form));
  });
  document.addEventListener("keydown", (e) => {
    if (editable(e.target)) return;
    const el = e.target && e.target.closest && e.target.closest("[data-ev-keydown],[data-ev-keydown\\.enter]");
    if (!el) return;
    if (e.key === "Enter" && !e.shiftKey && el.hasAttribute("data-ev-keydown.enter")) {
      e.preventDefault();
      fire("keydown.enter", el.getAttribute("data-ev-keydown.enter"), "value" in el ? el.value : e.key);
    } else if (el.hasAttribute("data-ev-keydown")) {
      if (e.target === el && e.key === " " && el.hasAttribute("data-ev-space")) e.preventDefault();
      fire("keydown", el.getAttribute("data-ev-keydown"), e.key);
    }
  });
  window.addEventListener("popstate", () => {
    fire("popstate", location.pathname + location.search, "");
  });

  const initUrl = location.pathname + location.search;
  if (initUrl && initUrl !== "/") fire("init-path", initUrl, "");

  function buildWsUrl() {
    const proto = location.protocol === "https:" ? "wss:" : "ws:";
    const sep = wsPath.includes("?") ? "&" : "?";
    const qs = new URLSearchParams();
    if (root.dataset.ecWsPath === "1" || legacyLiveRoot) qs.set("path", location.pathname + location.search);
    if (root.dataset.ecTenant) qs.set("tenant", root.dataset.ecTenant);
    const qstr = qs.toString();
    return proto + "//" + location.host + wsPath + (qstr ? sep + qstr : "");
  }

  function scheduleReconnect() {
    if (manualOffline || reconnectTimer) return;
    const delay = reconnectMs;
    reconnectMs = Math.min(reconnectMs * 2, 5000);
    reconnectTimer = setTimeout(() => {
      reconnectTimer = null;
      connectWs();
    }, delay);
  }

  function connectWs() {
    if (reconnectTimer) { clearTimeout(reconnectTimer); reconnectTimer = null; }
    if (ws && (ws.readyState === 0 || ws.readyState === 1)) return;
    ws = new WebSocket(buildWsUrl());
    ws.binaryType = "arraybuffer";
    Live.ws = ws;
    ws.onopen = () => {
      reconnectMs = 500;
      if (root && root.childNodes && root.childNodes.length > 0) {
        document.documentElement.setAttribute("data-mounted", "1");
      }
      ex.ec_on_ws_state(1);
      while (queuedFires.length > 0) {
        const [k, t, v] = queuedFires.shift();
        fire(k, t, v);
      }
    };
    ws.onclose = () => {
      if (Live.ws === ws) Live.ws = null;
      ex.ec_on_ws_state(0);
      scheduleReconnect();
    };
    ws.onmessage = (ev) => {
      if (ev.data instanceof ArrayBuffer) {
        withBuf(new Uint8Array(ev.data), (p, l) => ex.ec_on_ws_bin(p, l));
      }
    };
  }
  window.__EC_WASM__ = {
    ex,
    evalEc: (s) => withBuf(enc.encode(s), (p, l) => { ex.ec_eval(p, l); return str(ex.ec_res_ptr(), ex.ec_res_len()); }),
    fire,
    setOffline: (off) => { manualOffline = !!off; if (off && ws) ws.close(); else if (!off) connectWs(); }
  };
  syncRegions(root);
  if (wsPath && wsPath !== "none") {
    connectWs();
  } else {
    if (root && root.childNodes && root.childNodes.length > 0) {
      document.documentElement.setAttribute("data-mounted", "1");
    }
    while (queuedFires.length > 0) {
      const [k, t, v] = queuedFires.shift();
      fire(k, t, v);
    }
  }
})();
