// Enchant Browser WASM Syscall ABI (Fixed Host Trampoline — Zero App Logic)
// Exposes 6 raw syscalls to `enchant-browser.wasm` (`ec_dom_op`, `ec_ws_send_bin`,
// `ec_storage_put`, `ec_storage_get`, `ec_now_ms`, `ec_log`) and forwards DOM
// events + binary WebSocket ETF frames directly into pure Enchant in WASM.
(async function () {
  "use strict";
  const SVG_NS = "http://www.w3.org/2000/svg";
  const dec = new TextDecoder(), enc = new TextEncoder();
  let mem, ex, ws = null, manualOffline = false;
  const root = document.getElementById("ec-live-root") || document.getElementById("live-root") || document.body;

  // Compatibility no-op for legacy Loom shells calling `Live.connect(...)`
  window.Live = window.Live || { connect() {} };

  const str = (p, l) => dec.decode(new Uint8Array(mem.buffer, p, l));
  const bytes = (p, l) => new Uint8Array(mem.buffer, p, l).slice();
  const withBuf = (u8, fn) => {
    const p = ex.ec_alloc(u8.length);
    new Uint8Array(mem.buffer, p, u8.length).set(u8);
    try { return fn(p, u8.length); } finally { ex.ec_free(p, u8.length); }
  };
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
    const trimmed = html.trimStart();
    const inSvg = parent && parent.namespaceURI === SVG_NS && !trimmed.startsWith("<svg");
    const t = document.createElement("template");
    if (inSvg) {
      t.innerHTML = `<svg xmlns="${SVG_NS}">${html}</svg>`;
      return t.content.firstChild ? t.content.firstChild.firstChild : null;
    }
    t.innerHTML = html;
    return t.content.firstChild;
  };
  const findKeyed = (parent, key) => {
    for (let i = 0; i < parent.childNodes.length; i++) {
      const c = parent.childNodes[i];
      if (c.nodeType === 1 && c.getAttribute("data-key") === key) return c;
    }
    return null;
  };

  const imports = {
    env: {
      ec_dom_op(op, idx, pp, pl, ap, al, bp, bl) {
        const path = str(pp, pl), a = str(ap, al), b = str(bp, bl);
        if (op === 8) { root.innerHTML = a; document.documentElement.setAttribute("data-mounted", "1"); return; }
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
          if (a === "live:state") document.documentElement.setAttribute("data-live", b === "true" || b === "1" ? "1" : "0");
          document.dispatchEvent(new CustomEvent(a, { detail: b }));
          return;
        }
        const el = walkPath(path);
        if (!el) return;
        if (op === 1) { el.textContent = a; if (el.tagName === "TEXTAREA" && document.activeElement !== el) el.value = a; }
        else if (op === 2 && el.setAttribute) { el.setAttribute(a, b); if (a === "value" && "value" in el && document.activeElement !== el) el.value = b; }
        else if (op === 3 && el.removeAttribute) el.removeAttribute(a);
        else if (op === 4 && el.parentNode) { const f = parseFrag(a, el.parentNode); if (f) el.parentNode.replaceChild(f, el); }
        else if (op === 5) { const f = parseFrag(b, el); if (f) el.insertBefore(f, el.childNodes[idx] || null); }
        else if (op === 6) { const c = findKeyed(el, a); if (c) el.removeChild(c); }
        else if (op === 7) { const c = findKeyed(el, a); if (c) el.insertBefore(c, el.childNodes[idx] || null); }
        else if (op === 11 && el.focus) el.focus();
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

  const { instance } = await WebAssembly.instantiateStreaming(fetch(wasmUrl), imports);
  ex = instance.exports; mem = ex.memory;
  const bootRes = await fetch(bootUrl);
  const bootBytes = new Uint8Array(await bootRes.arrayBuffer());
  const rc = bootUrl.endsWith(".ecimg")
    ? withBuf(bootBytes, (p, l) => ex.ec_boot_ecimg(p, l))
    : withBuf(bootBytes, (p, l) => ex.ec_boot_source(p, l));
  if (rc !== 0) { console.error("enchant-wasm boot failed:", str(ex.ec_res_ptr(), ex.ec_res_len())); return; }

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

  document.addEventListener("click", (e) => {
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
    if (!el) return;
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
    const el = e.target && e.target.closest && e.target.closest("[data-ev-keydown],[data-ev-keydown\\.enter]");
    if (!el) return;
    if (e.key === "Enter" && !e.shiftKey && el.hasAttribute("data-ev-keydown.enter")) {
      e.preventDefault();
      fire("keydown.enter", el.getAttribute("data-ev-keydown.enter"), "value" in el ? el.value : e.key);
    } else if (el.hasAttribute("data-ev-keydown")) {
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

  function connectWs() {
    ws = new WebSocket(buildWsUrl());
    ws.binaryType = "arraybuffer";
    ws.onopen = () => ex.ec_on_ws_state(1);
    ws.onclose = () => { ex.ec_on_ws_state(0); if (!manualOffline) setTimeout(connectWs, 500); };
    ws.onmessage = (ev) => {
      if (ev.data instanceof ArrayBuffer) {
        withBuf(new Uint8Array(ev.data), (p, l) => ex.ec_on_ws_bin(p, l));
      }
    };
  }
  window.__EC_WASM__ = { ex, evalEc: (s) => withBuf(enc.encode(s), (p, l) => { ex.ec_eval(p, l); return str(ex.ec_res_ptr(), ex.ec_res_len()); }), fire, setOffline: (off) => { manualOffline = !!off; if (off && ws) ws.close(); else if (!off) connectWs(); } };
  connectWs();
})();
