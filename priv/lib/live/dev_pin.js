(() => {
  if (window.__loomPinMounted) return;
  window.__loomPinMounted = true;

  const TAGS = ['fix', 'bug', 'polish', 'copy', 'idea'];
  const STYLE_PROPS = [
    'display', 'position', 'box-sizing', 'width', 'height', 'min-width', 'min-height',
    'margin-top', 'margin-right', 'margin-bottom', 'margin-left',
    'padding-top', 'padding-right', 'padding-bottom', 'padding-left',
    'background-color', 'background-image', 'color', 'font-family', 'font-size',
    'font-weight', 'font-style', 'line-height', 'letter-spacing', 'text-align',
    'text-decoration', 'white-space', 'overflow', 'border-top', 'border-right',
    'border-bottom', 'border-left', 'border-radius', 'box-shadow', 'opacity',
    'flex-direction', 'flex-wrap', 'justify-content', 'align-items', 'gap',
    'grid-template-columns', 'grid-template-rows', 'vertical-align'
  ];

  const state = {
    config: null,
    picking: false,
    panel: null, // null | 'compose' | 'batch' | 'history'
    hovered: null,
    selected: null,
    sourceInfo: null,
    screenshot: null,
    capturing: false,
    captureError: null,
    capturePromise: null,
    captureGen: 0,
    tag: 'fix',
    note: '',
    harness: 'Agy',
    autoLaunch: false,
    busy: false,
    status: '',
    statusKind: '',
    batch: [],
    history: [],
    historyLoading: false,
    dimension: null,
    dimensionLoading: false,
    dimClientMod: null,
    dimSource: '(ns live.probe)\n(defn square-sum [a b]\n  (+ (* a a) (* b b)))',
    dimAnalysis: null,
    dimAnalyzing: false,
    dockPhysicsMod: null,
    dockEdge: 'bottom', // 'bottom' | 'right' | 'top' | 'left'
    dockRatio: 0.95,    // normalized position along snapped edge (0..1)
    dockDragPos: null,  // { left, top } while dragging
    dockDragging: false,
    dockSnapMs: 280,
    replyDrafts: {}, // thread_id -> string
    toastTimer: null
  };

  // ── Host & Shadow DOM ──
  const host = document.createElement('div');
  host.id = 'loom-pin-host';
  host.setAttribute('data-loom-pin-ignore', '1');
  const shadow = host.attachShadow({ mode: 'open' });

  const link = document.createElement('link');
  link.rel = 'stylesheet';
  link.href = '/__loom-pin/pin.css';
  shadow.appendChild(link);

  const root = document.createElement('div');
  shadow.appendChild(root);

  const mountHost = () => {
    if (!document.documentElement.contains(host)) {
      document.documentElement.appendChild(host);
    }
  };

  // ── Element Inspection & Source-Map Extraction ──
  const isOwnNode = (node) => !node || node === host || host.contains(node) || (node.closest && node.closest('[data-loom-pin-ignore]'));

  const findNearestSrc = (el) => {
    let cur = el;
    while (cur && cur.nodeType === 1 && cur !== document.documentElement) {
      const s = cur.getAttribute('data-bl-src');
      if (s) return { src: s, owner: cur };
      cur = cur.parentElement;
    }
    return { src: null, owner: null };
  };

  const elementPath = (el) => {
    const parts = [];
    let cur = el;
    while (cur && cur.nodeType === 1 && cur !== document.body && cur !== document.documentElement) {
      const tag = cur.localName || 'div';
      let idx = 1;
      let sib = cur.previousElementSibling;
      while (sib) {
        if (sib.localName === tag) idx++;
        sib = sib.previousElementSibling;
      }
      const id = cur.id ? `#${cur.id}` : '';
      parts.unshift(`${tag}${id}:nth-of-type(${idx})`);
      cur = cur.parentElement;
    }
    return parts.join(' > ');
  };

  const elementLabel = (el) => {
    if (!el || el === document.body) return 'Full page';
    const tag = (el.localName || 'element').toLowerCase();
    const part = el.getAttribute('data-part') || el.getAttribute('data-ui-component');
    const aria = el.getAttribute('aria-label') || el.getAttribute('title');
    const txt = (aria || el.innerText || el.textContent || '').replace(/\s+/g, ' ').trim();
    const kind = part ? `${part}` : tag;
    return txt ? `${kind} · ${txt.slice(0, 52)}` : kind;
  };

  const buildSourceHint = (el) => {
    if (!el || el === document.body) return {};
    const { src } = findNearestSrc(el);
    const txt = (el.innerText || el.textContent || '').replace(/\s+/g, ' ').trim().slice(0, 80);
    return {
      src: src || undefined,
      tag: (el.localName || '').toLowerCase(),
      id: el.id || undefined,
      part: el.getAttribute('data-part') || undefined,
      component: el.getAttribute('data-ui-component') || undefined,
      classes: Array.from(el.classList || []).slice(0, 8),
      text: txt || undefined
    };
  };

  const formatSrcShort = (info, rawSrc) => {
    if (info && info.found) {
      return `${info.file}:${info.line}${info.symbol ? ' · ' + info.symbol : ''}`;
    }
    if (rawSrc) {
      const [loc, sym] = rawSrc.split('|');
      const shortLoc = loc.split('/').slice(-2).join('/');
      return sym ? `${shortLoc} · ${sym}` : shortLoc;
    }
    return 'No source map';
  };

  const formatAge = (ms) => {
    if (!ms) return '';
    const diff = Math.max(0, Math.floor((Date.now() - ms) / 1000));
    if (diff < 60) return 'just now';
    if (diff < 3600) return `${Math.floor(diff / 60)}m ago`;
    if (diff < 86400) return `${Math.floor(diff / 3600)}h ago`;
    return `${Math.floor(diff / 86400)}d ago`;
  };

  const statusGlyph = (st) => {
    if (st === 'done') return '✓';
    if (st === 'in_progress') return '⚡';
    if (st === 'in_review') return '◉';
    return '●';
  };

  // ── Pure-Browser High-DPI PNG Screenshot Capture ──
  const cloneStyledSubtree = (node, depth = 0) => {
    if (depth > 18) return null;
    if (node.nodeType === 3) return document.createTextNode(node.nodeValue || '');
    if (node.nodeType !== 1) return null;
    if (isOwnNode(node)) return null;
    const tag = node.localName;
    if (tag === 'script' || tag === 'noscript' || tag === 'iframe') return null;

    const clone = document.createElement(tag);
    const cs = window.getComputedStyle(node);
    const styleParts = [];
    for (const p of STYLE_PROPS) {
      const v = cs.getPropertyValue(p);
      if (v) styleParts.push(`${p}:${v}`);
    }
    clone.setAttribute('style', styleParts.join(';'));

    if (tag === 'input' || tag === 'textarea') {
      clone.setAttribute('value', node.value || '');
      if (tag === 'textarea') clone.textContent = node.value || '';
    }
    if (tag === 'img' && node.complete && node.naturalWidth > 0) {
      try {
        const c = document.createElement('canvas');
        c.width = Math.min(node.naturalWidth, 480);
        c.height = Math.min(node.naturalHeight, 360);
        c.getContext('2d').drawImage(node, 0, 0, c.width, c.height);
        clone.setAttribute('src', c.toDataURL('image/png'));
      } catch (_) {}
    }

    for (const child of node.childNodes) {
      const cc = cloneStyledSubtree(child, depth + 1);
      if (cc) clone.appendChild(cc);
    }
    return clone;
  };

  const drawOverlayBadges = (ctx, w, h, targetRect, cropX, cropY, scale, pinNumber, footerText) => {
    if (targetRect) {
      const rx = (targetRect.left - cropX) * scale;
      const ry = (targetRect.top - cropY) * scale;
      const rw = Math.max(8, targetRect.width * scale);
      const rh = Math.max(8, targetRect.height * scale);

      ctx.save();
      ctx.fillStyle = 'rgba(255, 190, 122, 0.14)';
      ctx.strokeStyle = '#ffbe7a';
      ctx.lineWidth = 3;
      ctx.beginPath();
      if (typeof ctx.roundRect === 'function') {
        ctx.roundRect(rx, ry, rw, rh, 6);
      } else {
        ctx.rect(rx, ry, rw, rh);
      }
      ctx.fill();
      ctx.stroke();

      const bx = Math.max(16, Math.min(w - 16, rx));
      const by = Math.max(16, Math.min(h - 36, ry));
      ctx.fillStyle = '#ffbe7a';
      ctx.beginPath();
      ctx.arc(bx, by, 13, 0, Math.PI * 2);
      ctx.fill();
      ctx.strokeStyle = '#12181f';
      ctx.lineWidth = 2.5;
      ctx.stroke();
      ctx.fillStyle = '#181108';
      ctx.font = 'bold 13px monospace';
      ctx.textAlign = 'center';
      ctx.textBaseline = 'middle';
      ctx.fillText(String(pinNumber || 1), bx, by + 0.5);
      ctx.restore();
    }

    if (footerText) {
      const barH = 26;
      ctx.save();
      ctx.fillStyle = 'rgba(14, 20, 27, 0.92)';
      ctx.fillRect(0, h - barH, w, barH);
      ctx.fillStyle = '#6ee1cc';
      ctx.fillRect(0, h - barH, w, 1.5);
      ctx.fillStyle = '#eaf0f5';
      ctx.font = '600 11.5px monospace';
      ctx.textAlign = 'left';
      ctx.textBaseline = 'middle';
      ctx.fillText(footerText.slice(0, 92), 10, h - barH / 2 + 0.5);
      ctx.restore();
    }
  };

  const renderFallbackWireframe = (ctx, w, h, cropX, cropY, scale, targetEl) => {
    const bg = window.getComputedStyle(document.body).backgroundColor || '#141a21';
    ctx.fillStyle = bg === 'rgba(0, 0, 0, 0)' ? '#141a21' : bg;
    ctx.fillRect(0, 0, w, h);

    const nodes = document.querySelectorAll('header, nav, main, section, article, aside, form, button, a, input, textarea, h1, h2, h3, p, li, [data-part]');
    for (const el of nodes) {
      if (isOwnNode(el)) continue;
      const r = el.getBoundingClientRect();
      if (r.width <= 0 || r.height <= 0) continue;
      const x = (r.left - cropX) * scale;
      const y = (r.top - cropY) * scale;
      const rw = r.width * scale;
      const rh = r.height * scale;
      if (x + rw < 0 || y + rh < 0 || x > w || y > h) continue;
      const cs = window.getComputedStyle(el);
      if (cs.backgroundColor && cs.backgroundColor !== 'rgba(0, 0, 0, 0)') {
        ctx.fillStyle = cs.backgroundColor;
        ctx.fillRect(x, y, rw, rh);
      }
      if (cs.borderWidth && parseFloat(cs.borderWidth) > 0) {
        ctx.strokeStyle = cs.borderColor || 'rgba(140,160,180,0.35)';
        ctx.lineWidth = Math.max(1, parseFloat(cs.borderWidth) * scale);
        ctx.strokeRect(x, y, rw, rh);
      }
      if (el.childElementCount === 0 || el === targetEl) {
        const txt = (el.innerText || el.textContent || '').replace(/\s+/g, ' ').trim();
        if (txt) {
          ctx.fillStyle = cs.color || '#e8eef3';
          const fs = Math.max(10, Math.min(22, parseFloat(cs.fontSize || '14') * scale));
          ctx.font = `${cs.fontWeight || '400'} ${fs}px sans-serif`;
          ctx.textBaseline = 'top';
          ctx.fillText(txt.slice(0, 64), x + 4, y + 4, Math.max(20, rw - 8));
        }
      }
    }
  };

  const captureScreenshot = async (targetEl, pinNumber, footerLabel) => {
    const vw = Math.max(320, window.innerWidth || 1024);
    const vh = Math.max(240, window.innerHeight || 768);
    const rect = targetEl && targetEl !== document.body ? targetEl.getBoundingClientRect() : null;

    let cropX = 0, cropY = 0, cropW = vw, cropH = vh;
    if (rect && rect.width > 0 && rect.height > 0) {
      const padX = Math.max(110, rect.width * 0.45);
      const padY = Math.max(88, rect.height * 0.65);
      cropX = Math.max(0, Math.floor(rect.left - padX));
      cropY = Math.max(0, Math.floor(rect.top - padY));
      cropW = Math.min(vw - cropX, Math.ceil(rect.width + padX * 2));
      cropH = Math.min(vh - cropY, Math.ceil(rect.height + padY * 2));
      cropW = Math.max(Math.min(vw, 440), cropW);
      cropH = Math.max(Math.min(vh, 280), cropH);
    }

    // Keep screenshots crisp yet compact so 5-pin batches fit cleanly through station portal
    const maxOutW = 760;
    const maxOutH = 480;
    const scale = Math.min(1.25, maxOutW / cropW, maxOutH / cropH);
    const outW = Math.max(240, Math.round(cropW * scale));
    const outH = Math.max(160, Math.round(cropH * scale) + 26);

    const canvas = document.createElement('canvas');
    canvas.width = outW;
    canvas.height = outH;
    const ctx = canvas.getContext('2d');
    const footer = `📍 #${pinNumber || 1}  ${elementLabel(targetEl)}  ·  ${footerLabel || window.location.pathname}`;

    let svgRendered = false;
    try {
      const bodyClone = cloneStyledSubtree(document.body);
      if (bodyClone) {
        bodyClone.setAttribute('xmlns', 'http://www.w3.org/1999/xhtml');
        const bg = window.getComputedStyle(document.documentElement).backgroundColor ||
                   window.getComputedStyle(document.body).backgroundColor || '#141a21';
        const wrapperStyle = `margin:0;padding:0;width:${vw}px;height:${vh}px;overflow:hidden;background:${bg === 'rgba(0, 0, 0, 0)' ? '#ffffff' : bg};transform:translate(${-cropX}px,${-cropY}px);transform-origin:top left;`;
        const xml = new XMLSerializer().serializeToString(bodyClone);
        const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="${cropW}" height="${cropH}" viewBox="0 0 ${cropW} ${cropH}"><foreignObject width="100%" height="100%"><div xmlns="http://www.w3.org/1999/xhtml" style="${wrapperStyle}">${xml}</div></foreignObject></svg>`;
        const dataUrl = `data:image/svg+xml;charset=utf-8,${encodeURIComponent(svg)}`;
        const testCanvas = document.createElement('canvas');
        testCanvas.width = outW;
        testCanvas.height = outH;
        const testCtx = testCanvas.getContext('2d');
        await new Promise((resolve, reject) => {
          const img = new Image();
          img.onload = () => {
            testCtx.save();
            testCtx.scale(scale, scale);
            testCtx.drawImage(img, 0, 0);
            testCtx.restore();
            resolve();
          };
          img.onerror = reject;
          setTimeout(() => reject(new Error('timeout')), 1200);
          img.src = dataUrl;
        });
        testCanvas.toDataURL('image/png');
        ctx.drawImage(testCanvas, 0, 0);
        svgRendered = true;
      }
    } catch (_) {
      svgRendered = false;
    }

    if (!svgRendered) {
      try {
        renderFallbackWireframe(ctx, outW, outH - 26, cropX, cropY, scale, targetEl);
      } catch (_) {
        try {
          ctx.fillStyle = '#141a21';
          ctx.fillRect(0, 0, outW, outH - 26);
        } catch (_2) {}
      }
    }

    try {
      drawOverlayBadges(ctx, outW, outH, rect, cropX, cropY, scale, pinNumber, footer);
    } catch (_) {}

    try {
      const png = canvas.toDataURL('image/png');
      if (png && png.startsWith('data:image/png;base64,')) return png;
    } catch (_) {
      // Fallback: produce a clean untainted wireframe canvas if SVG tainted the primary canvas
      try {
        const fb = document.createElement('canvas');
        fb.width = outW;
        fb.height = outH;
        const fbCtx = fb.getContext('2d');
        if (fbCtx) {
          try {
            renderFallbackWireframe(fbCtx, outW, outH - 26, cropX, cropY, scale, targetEl);
          } catch (_2) {
            fbCtx.fillStyle = '#141a21';
            fbCtx.fillRect(0, 0, outW, outH - 26);
          }
          try {
            drawOverlayBadges(fbCtx, outW, outH, rect, cropX, cropY, scale, pinNumber, footer);
          } catch (_2) {}
          const png = fb.toDataURL('image/png');
          if (png && png.startsWith('data:image/png;base64,')) return png;
        }
      } catch (_2) {}
    }
    return null;
  };

  const downscalePng = (dataUrl, factor) => new Promise((resolve) => {
    if (!dataUrl || !dataUrl.startsWith('data:image/png;base64,')) return resolve(dataUrl);
    const img = new Image();
    img.onload = () => {
      const c = document.createElement('canvas');
      c.width = Math.max(200, Math.round(img.width * factor));
      c.height = Math.max(130, Math.round(img.height * factor));
      c.getContext('2d').drawImage(img, 0, 0, c.width, c.height);
      resolve(c.toDataURL('image/png'));
    };
    img.onerror = () => resolve(dataUrl);
    img.src = dataUrl;
  });

  const fitBatchBudget = async (pins) => {
    const budget = 850 * 1024; // comfortably under 1 MiB station portal limit
    const sizeOf = (ps) => ps.reduce((acc, p) => acc + (p.screenshot ? p.screenshot.length : 0), 0);
    let current = pins.map((p) => ({ ...p }));
    for (const factor of [0.75, 0.55]) {
      if (sizeOf(current) <= budget) break;
      current = await Promise.all(current.map(async (p) => ({
        ...p,
        screenshot: p.screenshot ? await downscalePng(p.screenshot, factor) : null
      })));
    }
    return current;
  };

  const captureNativeScreen = async () => {
    if (!navigator.mediaDevices || !navigator.mediaDevices.getDisplayMedia) {
      showToast('Native screen capture unavailable in this browser.', true);
      return;
    }
    try {
      const stream = await navigator.mediaDevices.getDisplayMedia({ video: { preferCurrentTab: true }, audio: false });
      const video = document.createElement('video');
      video.srcObject = stream;
      await video.play();
      await new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)));
      const canvas = document.createElement('canvas');
      const scale = Math.min(1, 900 / video.videoWidth);
      canvas.width = Math.round(video.videoWidth * scale);
      canvas.height = Math.round(video.videoHeight * scale);
      canvas.getContext('2d').drawImage(video, 0, 0, canvas.width, canvas.height);
      stream.getTracks().forEach((t) => t.stop());
      state.screenshot = canvas.toDataURL('image/png');
      render();
      showToast('Captured native screen frame.');
    } catch (_) {
      showToast('Screen capture cancelled.', true);
    }
  };

  // ── API Calls ──
  const fetchConfig = async () => {
    try {
      const res = await fetch('/__loom-pin/config', { headers: { 'Accept': 'application/json' } });
      if (!res.ok) return null;
      const data = await res.json();
      if (data && data.ok) {
        state.config = data;
        state.harness = data.harness || 'Agy';
        state.autoLaunch = Boolean(data.auto_launch && data.can_launch);
        return data;
      }
    } catch (_) {}
    return null;
  };

  const fetchSource = async (hint) => {
    if (!state.config || !state.config.can_view_source) return { found: false };
    try {
      const res = await fetch('/__loom-pin/source', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'X-Loom-Pin': '1' },
        body: JSON.stringify(hint)
      });
      if (res.ok) return await res.json();
    } catch (_) {}
    return { found: false };
  };

  const fetchHistory = async (silent = false) => {
    if (!silent) {
      state.historyLoading = true;
      render();
    }
    try {
      const res = await fetch('/__loom-pin/history', { headers: { 'Accept': 'application/json' } });
      const data = await res.json();
      if (res.ok && data.ok && Array.isArray(data.items)) {
        state.history = (data.items || []).filter(Boolean);
      }
      return data;
    } catch (_) {
      return { ok: false, items: state.history };
    } finally {
      state.historyLoading = false;
      render();
    }
  };

  const DOCK_STORAGE_KEY = 'loom_pin_dock_v1';
  const EDGE_NAMES = ['bottom', 'right', 'top', 'left'];
  const DOCK_MARGIN = 16;

  const loadSavedDock = () => {
    try {
      const raw = localStorage.getItem(DOCK_STORAGE_KEY);
      if (!raw) return;
      const parsed = JSON.parse(raw);
      if (parsed && EDGE_NAMES.includes(parsed.edge)) {
        state.dockEdge = parsed.edge;
        if (typeof parsed.ratio === 'number' && Number.isFinite(parsed.ratio)) {
          state.dockRatio = Math.max(0.02, Math.min(0.98, parsed.ratio));
        }
      }
    } catch (_) {}
  };
  loadSavedDock();

  const saveDock = () => {
    try {
      localStorage.setItem(DOCK_STORAGE_KEY, JSON.stringify({
        edge: state.dockEdge,
        ratio: state.dockRatio
      }));
    } catch (_) {}
  };

  // Load Enchant-compiled loom.motif.dock physics ES module asynchronously
  import('/__loom-pin/dock-physics.mjs').then((m) => { state.dockPhysicsMod = m; }).catch(() => {});

  const dockPhysics = () => {
    const m = state.dockPhysicsMod;
    if (m && m.snap_edge && m.project_pos) return m;
    const clamp_num = (v, lo, hi) => (v < lo ? lo : (v > hi ? hi : v));
    return {
      clamp_num,
      project_pos: (pos, vel, h, lo, hi) => clamp_num(pos + vel * h, lo, hi),
      snap_edge: (cx, cy, vw, vh) => {
        const dl = cx, dr = vw - cx, dt = cy, db = vh - cy;
        return Math.min(dt, db) < Math.min(dl, dr) ? (dt < db ? 2 : 0) : (dl < dr ? 3 : 1);
      },
      edge_orientation: (e) => (e === 1 || e === 3 ? 1 : 0),
      throw_duration_ms: (s) => clamp_num(230 + s * 95, 220, 400)
    };
  };

  const computeDockStyle = (dockW, dockH) => {
    const vw = window.innerWidth;
    const vh = window.innerHeight;
    if (state.dockDragPos) {
      return { left: state.dockDragPos.left, top: state.dockDragPos.top };
    }
    const maxL = Math.max(DOCK_MARGIN, vw - dockW - DOCK_MARGIN);
    const maxT = Math.max(DOCK_MARGIN, vh - dockH - DOCK_MARGIN);
    const spanX = Math.max(0, maxL - DOCK_MARGIN);
    const spanY = Math.max(0, maxT - DOCK_MARGIN);
    switch (state.dockEdge) {
      case 'top':    return { left: DOCK_MARGIN + spanX * state.dockRatio, top: DOCK_MARGIN };
      case 'left':   return { left: DOCK_MARGIN, top: DOCK_MARGIN + spanY * state.dockRatio };
      case 'right':  return { left: maxL, top: DOCK_MARGIN + spanY * state.dockRatio };
      default:       return { left: DOCK_MARGIN + spanX * state.dockRatio, top: maxT };
    }
  };

  const positionDockAndPanel = () => {
    const dockEl = root.querySelector('.lp-dock');
    if (!dockEl) return;
    const rect = dockEl.getBoundingClientRect();
    const w = rect.width || 116;
    const h = rect.height || 40;
    const pos = computeDockStyle(w, h);
    dockEl.style.left = `${Math.round(pos.left)}px`;
    dockEl.style.top = `${Math.round(pos.top)}px`;
    dockEl.style.setProperty('--lp-snap-ms', `${Math.round(state.dockSnapMs)}ms`);

    const panelEl = root.querySelector('.lp-panel');
    if (panelEl) {
      panelEl.style.left = 'auto';
      panelEl.style.right = 'auto';
      panelEl.style.top = 'auto';
      panelEl.style.bottom = 'auto';
      const gap = 12;
      if (state.dockEdge === 'top') {
        panelEl.style.top = `${Math.round(pos.top + h + gap)}px`;
        panelEl.style.right = state.dockRatio > 0.5 ? '20px' : 'auto';
        panelEl.style.left = state.dockRatio <= 0.5 ? '20px' : 'auto';
      } else if (state.dockEdge === 'left') {
        panelEl.style.left = `${Math.round(pos.left + w + gap)}px`;
        panelEl.style.bottom = state.dockRatio > 0.5 ? '20px' : 'auto';
        panelEl.style.top = state.dockRatio <= 0.5 ? '20px' : 'auto';
      } else if (state.dockEdge === 'right') {
        panelEl.style.right = `${Math.round(window.innerWidth - pos.left + gap)}px`;
        panelEl.style.bottom = state.dockRatio > 0.5 ? '20px' : 'auto';
        panelEl.style.top = state.dockRatio <= 0.5 ? '20px' : 'auto';
      } else {
        panelEl.style.bottom = `${Math.round(window.innerHeight - pos.top + gap)}px`;
        panelEl.style.right = state.dockRatio > 0.5 ? '20px' : 'auto';
        panelEl.style.left = state.dockRatio <= 0.5 ? '20px' : 'auto';
      }
    }
  };

  window.addEventListener('resize', () => {
    if (!state.dockDragging) positionDockAndPanel();
  });

  const loadDimension = async () => {
    state.dimensionLoading = true;
    render();
    try {
      const [res, mod] = await Promise.all([
        fetch('/__loom-pin/dimension', { headers: { 'Accept': 'application/json' } }),
        state.dimClientMod ? Promise.resolve(state.dimClientMod) : import('/__loom-pin/dimension-client.mjs').catch(() => null)
      ]);
      if (mod) state.dimClientMod = mod;
      const data = await res.json();
      if (data && data.ok) state.dimension = data;
    } catch (_) {}
    finally {
      state.dimensionLoading = false;
      render();
    }
  };

  const analyzeDimensionSource = async () => {
    state.dimAnalyzing = true;
    render();
    try {
      const res = await fetch('/__loom-pin/dimension/analyze', {
        method: 'POST',
        headers: { 'Content-Type': 'text/plain; charset=utf-8', 'X-Loom-Pin': '1' },
        body: state.dimSource || ''
      });
      state.dimAnalysis = await res.json();
    } catch (e) {
      state.dimAnalysis = { ok: false, error: String(e) };
    } finally {
      state.dimAnalyzing = false;
      render();
    }
  };

  const replyToThread = async (threadId, message) => {
    const text = String(message || '').trim();
    if (!text) return { ok: false, error: 'Write a message first' };
    state.busy = true;
    render();
    try {
      const res = await fetch('/__loom-pin/reply', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'X-Loom-Pin': '1' },
        body: JSON.stringify({ thread_id: threadId, message: text })
      });
      const data = await res.json();
      if (res.ok && data.ok) {
        state.replyDrafts[threadId] = '';
        showToast('Reply sent.');
        await fetchHistory(true);
      } else {
        showToast(data.error || 'Could not send reply', true);
      }
      return data;
    } catch (e) {
      showToast(e.message || 'Network error', true);
      return { ok: false, error: e.message };
    } finally {
      state.busy = false;
      render();
    }
  };

  const sendPinsPayload = async (pins, { launch = false, sendInbox = true, title = '' } = {}) => {
    const canLaunch = Boolean(state.config && state.config.can_launch);
    const doLaunch = Boolean(launch && canLaunch);
    state.busy = true;
    state.status = doLaunch ? `Sending & launching ${state.harness}…` : `Sending to ${state.config?.owner || 'inbox'}…`;
    state.statusKind = '';
    render();
    try {
      const fitted = await fitBatchBudget(pins);
      const res = await fetch(doLaunch && !sendInbox ? '/__loom-pin/launch' : '/__loom-pin/send', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'X-Loom-Pin': '1' },
        body: JSON.stringify({
          pins: fitted,
          launch: doLaunch,
          send_inbox: sendInbox,
          harness: state.harness,
          title
        })
      });
      const data = await res.json();
      state.busy = false;
      if (res.ok && data.ok) {
        const launchOk = data.launch && data.launch.ok;
        const inboxOk = data.inbox && data.inbox.ok;
        const msg = launchOk && inboxOk
          ? `Pinned to #${data.topics[0]} & launched ${state.harness} session`
          : launchOk
          ? `Launched ${state.harness} session for ${state.config?.project || 'project'}`
          : `Sent ${pins.length > 1 ? pins.length + ' pins' : 'pin'} to ${state.config?.owner || 'inbox'} (#${data.topics[0]})`;
        state.status = msg;
        state.statusKind = 'ok';
        state.panel = null;
        state.note = '';
        render();
        const warn = Array.isArray(data.screenshot_warnings) && data.screenshot_warnings.length
          ? ` (screenshot warning: ${data.screenshot_warnings[0]})`
          : '';
        showToast(msg + warn, Boolean(warn));
        fetchHistory(true);
        return data;
      } else {
        const err = (data.inbox && data.inbox.error) || (data.launch && data.launch.error) || data.error || 'Failed to send pin';
        state.status = err;
        state.statusKind = 'err';
        render();
        showToast(err, true);
        return data;
      }
    } catch (e) {
      state.busy = false;
      state.status = e.message || 'Network error';
      state.statusKind = 'err';
      render();
      showToast(state.status, true);
      return { ok: false, error: state.status };
    }
  };

  // ── Selection & Batch Flow ──
  const buildCurrentPin = () => {
    const el = state.selected || document.body;
    const hint = buildSourceHint(el);
    return {
      element: elementLabel(el),
      selector: elementPath(el),
      url: window.location.href,
      viewport: `${window.innerWidth}x${window.innerHeight}`,
      tag: state.tag,
      note: state.note.trim(),
      src: hint.src || null,
      source_hint: hint,
      sourceInfo: state.sourceInfo,
      screenshot: state.screenshot
    };
  };

  const isValidPngDataUrl = (s) => typeof s === 'string' && s.startsWith('data:image/png;base64,') && s.length > 32;

  const preserveTextareaAndRender = () => {
    const active = shadow.activeElement;
    const wasTa = active && active.classList && active.classList.contains('lp-textarea');
    const selStart = wasTa ? active.selectionStart : null;
    const selEnd = wasTa ? active.selectionEnd : null;
    render();
    const ta = shadow.querySelector('.lp-textarea');
    if (ta && wasTa) {
      ta.focus();
      if (typeof selStart === 'number' && typeof selEnd === 'number') {
        try { ta.setSelectionRange(selStart, selEnd); } catch (_) {}
      }
    }
  };

  const selectElement = async (el) => {
    const gen = ++state.captureGen;
    state.picking = false;
    state.hovered = null;
    state.selected = el || document.body;
    state.panel = 'compose';
    state.status = '';
    state.statusKind = '';
    state.sourceInfo = null;
    state.screenshot = null;
    state.capturing = true;
    state.captureError = null;
    render();
    const ta0 = shadow.querySelector('.lp-textarea');
    if (ta0) ta0.focus();

    const target = state.selected;
    const hint = buildSourceHint(target);
    const pinNum = state.batch.length + 1;
    const canSrc = Boolean(state.config && state.config.can_view_source);
    const footerLabel = canSrc ? formatSrcShort(null, hint.src) : window.location.pathname;

    const job = (async () => {
      try {
        const srcPromise = fetchSource(hint).catch(() => null);
        const shotPromise = captureScreenshot(target, pinNum, footerLabel)
          .then((shot) => {
            if (state.captureGen === gen && isValidPngDataUrl(shot)) {
              state.screenshot = shot;
              preserveTextareaAndRender();
            }
            return shot;
          })
          .catch((err) => {
            if (state.captureGen === gen) state.captureError = err?.message || 'Capture failed';
            return null;
          });

        const [srcInfo, shot] = await Promise.all([srcPromise, shotPromise]);
        if (state.captureGen !== gen) return;
        state.sourceInfo = srcInfo;
        if (isValidPngDataUrl(shot) && !state.screenshot) {
          state.screenshot = shot;
        }
        if (canSrc && srcInfo && srcInfo.found && !hint.src) {
          try {
            const labeledShot = await captureScreenshot(target, pinNum, formatSrcShort(srcInfo, null));
            if (state.captureGen === gen && isValidPngDataUrl(labeledShot)) {
              state.screenshot = labeledShot;
            }
          } catch (_) {}
        }
      } finally {
        if (state.captureGen === gen) {
          state.capturing = false;
          if (state.capturePromise === job) state.capturePromise = null;
          if (!isValidPngDataUrl(state.screenshot) && !state.captureError) {
            state.captureError = 'Could not capture PNG screenshot';
          }
          preserveTextareaAndRender();
        }
      }
    })();

    state.capturePromise = job;
    await job;
  };

  const ensureScreenshotReady = async () => {
    if (state.capturePromise) {
      try { await state.capturePromise; } catch (_) {}
    }
    if (!isValidPngDataUrl(state.screenshot)) {
      const target = state.selected || document.body;
      const hint = buildSourceHint(target);
      const canSrc = Boolean(state.config && state.config.can_view_source);
      const label = canSrc ? formatSrcShort(state.sourceInfo, hint.src) : window.location.pathname;
      try {
        const shot = await captureScreenshot(target, state.batch.length + 1, label);
        if (isValidPngDataUrl(shot)) {
          state.screenshot = shot;
          state.captureError = null;
        }
      } catch (err) {
        state.captureError = err?.message || 'Could not capture PNG screenshot';
      }
    }
  };

  const pushCurrentToBatch = () => {
    if (state.batch.length >= 5) {
      showToast('A batch holds up to 5 pins — send this batch first!', true);
      state.panel = 'batch';
      render();
      return;
    }
    const pin = buildCurrentPin();
    const el = state.selected;
    const r = el && el !== document.body ? el.getBoundingClientRect() : null;
    state.batch.push({
      ...pin,
      id: Date.now() + Math.random(),
      markerX: r ? Math.max(16, Math.min(window.innerWidth - 16, r.left + 8)) : window.innerWidth - 48,
      markerY: r ? Math.max(16, Math.min(window.innerHeight - 16, r.top + 8)) : 48
    });
    state.note = '';
    state.panel = 'batch';
    state.selected = null;
    render();
    showToast(`Added pin #${state.batch.length} to batch`);
  };

  const addCurrentToBatch = () => {
    if (isValidPngDataUrl(state.screenshot) && !state.capturePromise) {
      pushCurrentToBatch();
      return;
    }
    return ensureScreenshotReady().then(() => pushCurrentToBatch());
  };

  const sendCurrent = async (launch) => {
    await ensureScreenshotReady();
    const pin = buildCurrentPin();
    return await sendPinsPayload([pin], { launch: launch || state.autoLaunch, sendInbox: true });
  };

  const sendBatch = async (launch) => {
    if (!state.batch.length) return null;
    const payloadPins = state.batch.map(({ id, markerX, markerY, sourceInfo, ...p }) => p);
    const res = await sendPinsPayload(payloadPins, { launch, sendInbox: true });
    if (res && res.ok) {
      state.batch = [];
      render();
    }
    return res;
  };

  // ── Toast ──
  let toastEl = null;
  const showToast = (msg, err = false) => {
    if (toastEl) toastEl.remove();
    clearTimeout(state.toastTimer);
    toastEl = document.createElement('div');
    toastEl.className = `lp-toast${err ? ' err' : ''}`;
    toastEl.innerHTML = `<span>${err ? '⚠' : '✦'}</span><span></span>`;
    toastEl.lastChild.textContent = msg;
    shadow.appendChild(toastEl);
    state.toastTimer = setTimeout(() => {
      if (toastEl) toastEl.remove();
      toastEl = null;
    }, 4200);
  };

  const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

  // ── Rendering ──
  const renderHighlight = () => {
    let hl = shadow.querySelector('.lp-highlight');
    let hud = shadow.querySelector('.lp-hud');
    const target = state.picking ? state.hovered : null;
    if (!target) {
      if (hl) hl.remove();
      if (hud) hud.remove();
      return;
    }
    const r = target.getBoundingClientRect();
    if (!hl) {
      hl = document.createElement('div');
      hl.className = 'lp-highlight';
      shadow.appendChild(hl);
    }
    hl.style.left = `${r.left}px`;
    hl.style.top = `${r.top}px`;
    hl.style.width = `${Math.max(4, r.width)}px`;
    hl.style.height = `${Math.max(4, r.height)}px`;

    if (!hud) {
      hud = document.createElement('div');
      hud.className = 'lp-hud';
      shadow.appendChild(hud);
    }
    const canSrc = Boolean(state.config && state.config.can_view_source);
    const { src } = canSrc ? findNearestSrc(target) : { src: null };
    hud.innerHTML = `
      <div class="lp-hud-top">
        <span>${esc(elementLabel(target))}</span>
        <span class="lp-hud-dims">${Math.round(r.width)}×${Math.round(r.height)}</span>
      </div>
      ${canSrc ? `<div class="lp-hud-src">${esc(src ? formatSrcShort(null, src) : 'Click to inspect & resolve .bl source')}</div>` : ''}
      <div class="lp-hud-hint">Click to pin · [ / ] parent/child · Esc cancel</div>
    `;
    const hudH = canSrc ? 66 : 48;
    const top = r.top > hudH + 12 ? r.top - hudH - 8 : Math.min(window.innerHeight - hudH - 8, r.bottom + 10);
    const left = Math.max(8, Math.min(window.innerWidth - 340, r.left));
    hud.style.left = `${left}px`;
    hud.style.top = `${top}px`;
  };

  const renderMarkers = () => {
    shadow.querySelectorAll('.lp-marker').forEach((n) => n.remove());
    state.batch.forEach((item, i) => {
      const m = document.createElement('button');
      m.type = 'button';
      m.className = 'lp-marker';
      m.style.left = `${item.markerX}px`;
      m.style.top = `${item.markerY}px`;
      m.title = `#${i + 1} ${item.note || item.element}`;
      m.textContent = String(i + 1);
      m.addEventListener('click', (e) => {
        e.stopPropagation();
        state.panel = 'batch';
        render();
      });
      shadow.appendChild(m);
    });
  };

  const render = () => {
    mountHost();
    renderHighlight();
    renderMarkers();

    const cfg = state.config || {
      project: 'Enchant', topic: 'pin/app', owner: 'owner', role: 'owner',
      viewer: 'dev', harnesses: ['Agy', 'Claude', 'Codex'], can_launch: true, can_view_source: true
    };
    const ownerMode = cfg.role !== 'reporter';
    const batchCount = state.batch.length;
    const activeHistCount = (state.history || []).filter((h) => h && h.status !== 'done').length;

    let panelHtml = '';
    if (state.panel === 'compose') {
      const hint = buildSourceHint(state.selected || document.body);
      const srcLine = cfg.can_view_source ? formatSrcShort(state.sourceInfo, hint.src) : `Sending to @${cfg.owner || 'owner'} · as @${cfg.viewer}`;
      const snippet = cfg.can_view_source && state.sourceInfo && state.sourceInfo.found && Array.isArray(state.sourceInfo.snippet)
        ? `<div class="lp-code">${state.sourceInfo.snippet.map((l) =>
            `<div class="lp-code-line${l.focus ? ' focus' : ''}"><span class="lp-code-ln">${l.line}</span><span>${esc(l.text)}</span></div>`
          ).join('')}</div>`
        : '';
      const shotHtml = state.screenshot
        ? `<div class="lp-shot-wrap">
             <img src="${state.screenshot}" alt="Captured screenshot"/>
             <div class="lp-shot-pill">
               <button type="button" class="lp-mini-btn" data-act="recapture">Recapture</button>
               <button type="button" class="lp-mini-btn" data-act="native-shot">OS Shot</button>
             </div>
           </div>`
        : state.capturing
        ? `<div class="lp-shot-wrap" style="height:64px;color:var(--lp-muted);font-size:12px;">Capturing screenshot…</div>`
        : `<div class="lp-shot-wrap" style="height:64px;color:var(--lp-muted);font-size:12px;">
             <span>${esc(state.captureError || 'Screenshot unavailable')}</span>
             <div class="lp-shot-pill">
               <button type="button" class="lp-mini-btn" data-act="recapture">Recapture</button>
               <button type="button" class="lp-mini-btn" data-act="native-shot">OS Shot</button>
             </div>
           </div>`;

      panelHtml = `
        <div class="lp-panel" role="dialog" aria-label="Loom Pin">
          <div class="lp-head">
            <div class="lp-brand">
              <span class="lp-dot"></span>
              <span class="lp-proj">${esc(cfg.project)}</span>
              <span class="lp-meta-pill">${ownerMode ? '#' + esc(cfg.topic) : '@' + esc(cfg.viewer)}</span>
              ${cfg.workspace_place_url ? `<a class="lp-meta-pill" href="${esc(cfg.workspace_place_url)}" target="_blank" rel="noopener" style="text-decoration:none;color:inherit">${esc(cfg.workspace_label || 'Workspace')} ↗</a>` : ''}
            </div>
            <button type="button" class="lp-close" data-act="close" aria-label="Close">×</button>
          </div>
          <div class="lp-body">
            <div class="lp-target-bar">
              <div class="lp-target-info">
                <div class="lp-target-name">${esc(elementLabel(state.selected))}</div>
                <div class="lp-target-src">${esc(srcLine)}</div>
              </div>
              <div class="lp-mini-actions">
                <button type="button" class="lp-mini-btn" data-act="parent" title="Select parent">↑ Parent</button>
                <button type="button" class="lp-mini-btn" data-act="repick" title="Pick another element">Pick</button>
              </div>
            </div>
            ${snippet}
            ${shotHtml}
            <div class="lp-row">
              <div class="lp-chips">
                ${TAGS.map((t) => `<button type="button" class="lp-chip${state.tag === t ? ' active' : ''}" data-tag="${t}">${t}</button>`).join('')}
              </div>
              ${cfg.can_launch ? `
                <select class="lp-select" data-act="harness" aria-label="Session harness">
                  ${(cfg.harnesses || ['Agy', 'Claude', 'Codex']).map((h) => `<option value="${esc(h)}"${state.harness === h ? ' selected' : ''}>⚡ ${esc(h)}</option>`).join('')}
                </select>` : ''}
            </div>
            <textarea class="lp-textarea" placeholder="${cfg.can_launch
              ? 'What should change here? (⌘↵ inbox · ⌘⇧↵ inbox + launch · ⌘B batch)'
              : 'Describe what should change here… (⌘B add to batch · ⌘↵ send to ' + esc(cfg.owner || 'owner') + ')'}">${esc(state.note)}</textarea>
            <div class="lp-row">
              ${cfg.can_launch ? `
                <label class="lp-toggle">
                  <input type="checkbox" data-act="auto-launch"${state.autoLaunch ? ' checked' : ''}/>
                  <span>Auto-launch ${esc(state.harness)} (${esc(cfg.via || 'dev')})</span>
                </label>` : `<span class="lp-status">Tip: queue multiple items with <strong>+ Batch</strong></span>`}
              ${state.status ? `<span class="lp-status ${state.statusKind}">${esc(state.status)}</span>` : ''}
            </div>
          </div>
          <div class="lp-foot">
            <button type="button" class="lp-btn${!cfg.can_launch ? ' accent' : ''}" data-act="add-batch" ${state.busy ? 'disabled' : ''}>+ Batch${batchCount ? ` (${batchCount})` : ''}</button>
            <div style="display:flex;gap:6px;">
              <button type="button" class="lp-btn ${cfg.can_launch ? 'accent' : 'launch'}" data-act="send" ${state.busy ? 'disabled' : ''}>${cfg.can_launch ? 'Send to Inbox' : 'Send to @' + esc(cfg.owner || 'owner')}</button>
              ${cfg.can_launch ? `<button type="button" class="lp-btn launch" data-act="send-launch" ${state.busy ? 'disabled' : ''}>⚡ Launch</button>` : ''}
            </div>
          </div>
        </div>`;
    } else if (state.panel === 'batch') {
      panelHtml = `
        <div class="lp-panel" role="dialog" aria-label="Loom Pin Batch">
          <div class="lp-head">
            <div class="lp-brand">
              <span class="lp-dot" style="background:var(--lp-amber);box-shadow:0 0 10px var(--lp-amber)"></span>
              <span class="lp-proj">Batch Queue (${batchCount}/5)</span>
              <span class="lp-meta-pill">${esc(cfg.project)}</span>
            </div>
            <button type="button" class="lp-close" data-act="close" aria-label="Close">×</button>
          </div>
          <div class="lp-body">
            ${batchCount === 0
              ? `<div style="color:var(--lp-muted);font-size:12.5px;padding:12px 0;">No pins queued yet. Click <strong>Pin</strong> to pick elements and send them together as one request.</div>`
              : state.batch.map((item, i) => `
                  <div class="lp-batch-item">
                    <span class="lp-batch-num">${i + 1}</span>
                    ${item.screenshot ? `<img class="lp-batch-thumb" src="${item.screenshot}" alt="Pin ${i + 1}"/>` : ''}
                    <div class="lp-batch-text">
                      <div class="lp-batch-note">[${esc(item.tag)}] ${esc(item.note || item.element)}</div>
                      <div class="lp-batch-src">${esc(cfg.can_view_source ? formatSrcShort(item.sourceInfo, item.src) : item.element)}</div>
                    </div>
                    <button type="button" class="lp-close" data-remove="${i}" aria-label="Remove">×</button>
                  </div>`).join('')}
            <div class="lp-row">
              <button type="button" class="lp-mini-btn" data-act="repick">+ Pick another element</button>
              ${cfg.can_launch ? `
                <select class="lp-select" data-act="harness" aria-label="Session harness">
                  ${(cfg.harnesses || ['Agy', 'Claude', 'Codex']).map((h) => `<option value="${esc(h)}"${state.harness === h ? ' selected' : ''}>⚡ ${esc(h)}</option>`).join('')}
                </select>` : ''}
            </div>
            ${state.status ? `<div class="lp-status ${state.statusKind}">${esc(state.status)}</div>` : ''}
          </div>
          <div class="lp-foot">
            <button type="button" class="lp-btn" data-act="clear-batch" ${batchCount === 0 || state.busy ? 'disabled' : ''}>Clear</button>
            <div style="display:flex;gap:6px;">
              <button type="button" class="lp-btn accent" data-act="send-batch" ${batchCount === 0 || state.busy ? 'disabled' : ''}>${cfg.can_launch ? 'Send Batch' : `Send ${batchCount} to @${esc(cfg.owner || 'owner')}`}</button>
              ${cfg.can_launch ? `<button type="button" class="lp-btn launch" data-act="launch-batch" ${batchCount === 0 || state.busy ? 'disabled' : ''}>⚡ 1 Session (${batchCount})</button>` : ''}
            </div>
          </div>
        </div>`;
    } else if (state.panel === 'history') {
      panelHtml = `
        <div class="lp-panel" role="dialog" aria-label="Past Pin Requests">
          <div class="lp-head">
            <div class="lp-brand">
              <span class="lp-dot" style="background:#9bc1ff;box-shadow:0 0 10px #9bc1ff"></span>
              <span class="lp-proj">${ownerMode ? 'Project Requests' : 'Your Requests'} (${state.history.length})</span>
              <span class="lp-meta-pill">${esc(cfg.project)}</span>
            </div>
            <div style="display:flex;align-items:center;gap:4px;">
              <button type="button" class="lp-mini-btn" data-act="refresh-history">${state.historyLoading ? '…' : '↻'}</button>
              <button type="button" class="lp-close" data-act="close" aria-label="Close">×</button>
            </div>
          </div>
          <div class="lp-body">
            ${state.history.length === 0
              ? `<div style="color:var(--lp-muted);font-size:12.5px;padding:12px 0;">${state.historyLoading ? 'Loading request history…' : 'No requests sent on this project yet.'}</div>`
              : (state.history || []).filter(Boolean).map((item) => {
                  const tid = item.thread_id;
                  const draft = state.replyDrafts[tid] || '';
                  return `
                    <div class="lp-hist-card" data-thread-id="${esc(tid)}">
                      <div class="lp-hist-top">
                        <div class="lp-hist-title" title="${esc(item.title)}">${esc(item.title || 'Visual Pin')}</div>
                        <span class="lp-badge ${esc(item.status)}">${statusGlyph(item.status)} ${esc(item.status_label)}</span>
                      </div>
                      <div class="lp-hist-meta">
                        <span>${item.pin_count} ${item.pin_count === 1 ? 'pin' : 'pins'}</span>
                        <span>·</span>
                        <span>@${esc(item.reporter)}</span>
                        <span>·</span>
                        <span>${esc(formatAge(item.updated || item.created))}</span>
                      </div>
                      ${Array.isArray(item.pins) && item.pins.length ? `
                        <div class="lp-hist-pins">
                          ${item.pins.slice(0, 5).map((p) =>
                            `<div><strong>#${p.index} [${esc(p.tag)}]</strong> ${esc(p.note || p.element)}</div>`
                          ).join('')}
                        </div>` : ''}
                      ${Array.isArray(item.replies) && item.replies.length ? `
                        <div class="lp-hist-replies">
                          ${item.replies.slice(-3).map((r) =>
                            `<div><span class="lp-reply-sender">@${esc(r.sender)}</span><span>${esc(r.body)}</span></div>`
                          ).join('')}
                        </div>` : ''}
                      <div class="lp-reply-row">
                        <input type="text" class="lp-reply-input" data-reply-input="${esc(tid)}" value="${esc(draft)}" placeholder="Add follow-up note…"/>
                        <button type="button" class="lp-mini-btn" data-reply-send="${esc(tid)}" ${state.busy ? 'disabled' : ''}>Reply</button>
                      </div>
                    </div>`;
                }).join('')}
          </div>
          <div class="lp-foot">
            <span class="lp-status">Synced live with Work Inbox</span>
            <button type="button" class="lp-btn accent" data-act="repick">+ New Pin</button>
          </div>
        </div>`;
    }

    else if (state.panel === 'dimension') {
      const dim = state.dimension;
      const p = (dim && dim.primitives) || {};
      const g = (dim && dim.graph) || {};
      const mod = state.dimClientMod;
      const scoreFn = mod && (mod.readiness_score || mod['readiness-score']);
      const saveFn  = mod && (mod.wire_savings_x  || mod['wire-savings-x']);
      const score = scoreFn ? scoreFn(Boolean(p['zero-rc-immortal']), Boolean(p['in-process-anf']), Boolean(p['wire-slot-crdt']), Boolean(p['temporal-diff'])) : (dim ? 100 : 0);
      const wireX = saveFn ? Math.round(saveFn(4200, 12)) : 350;
      const a = state.dimAnalysis;
      const defsHtml = a && Array.isArray(a.defs) && a.defs.length
        ? a.defs.map((d) => `<span class="lp-meta-pill">${esc(d.name)}/${d.arity} ${d['pure?'] ? 'pure' : 'io'}</span>`).join(' ')
        : '';
      panelHtml = `
        <div class="lp-panel" role="dialog" aria-label="Enchant Dimension">
          <div class="lp-head">
            <div class="lp-brand">
              <span class="lp-dot" style="background:#10b981;box-shadow:0 0 10px #10b981"></span>
              <span class="lp-proj">Enchant Dimension</span>
              <span class="lp-meta-pill">${mod ? 'ANF→JS Module ✓' : 'Loading JS…'} · ${score}/100</span>
            </div>
            <button type="button" class="lp-close" data-act="close" aria-label="Close">×</button>
          </div>
          <div class="lp-body" style="max-height:70vh;overflow:auto;">
            ${state.dimensionLoading && !dim ? '<div style="font-size:12px;color:var(--lp-muted);">Probing Enchant Native primitives…</div>' : `
              <div style="display:flex;flex-wrap:wrap;gap:6px;margin-bottom:10px;">
                <span class="lp-meta-pill">${p['zero-rc-immortal'] ? '✓' : '·'} TAG_IMMORTAL</span>
                <span class="lp-meta-pill">${p['in-process-anf'] ? '✓' : '·'} In-Process ANF</span>
                <span class="lp-meta-pill">${p['wire-slot-crdt'] ? '✓' : '·'} Wire CRDT (${wireX}×)</span>
                <span class="lp-meta-pill">${p['temporal-diff'] ? '✓' : '·'} Temporal Diff</span>
              </div>
              <div style="font-size:11.5px;color:var(--lp-muted);margin-bottom:10px;">
                ANF Graph: ${g.mounted ? `${g.modules} modules · ${g.views} views · ${g.invariants} invariants · ${g.reloads} reloads` : 'standby (call live.dev-pin/register-dimension-graph!)'}
              </div>
              <div style="font-size:11.5px;font-weight:600;margin-bottom:4px;">Live ANF Analyzer + ES-Module JS Compiler</div>
              <textarea class="lp-textarea" data-act="dim-source" rows="4" style="font-family:monospace;font-size:11.5px;">${esc(state.dimSource)}</textarea>
              ${a ? `
                <div style="margin-top:8px;font-size:11.5px;">
                  <div style="display:flex;gap:6px;flex-wrap:wrap;margin-bottom:6px;">
                    <span class="lp-meta-pill">${a.ok ? '✓ OK' : '✕ Error'} · ${a.elapsed_us || 0} µs</span>
                    ${a.nodes ? `<span class="lp-meta-pill">${a.nodes} ANF nodes</span>` : ''}
                    ${defsHtml}
                  </div>
                  ${a.error ? `<div style="color:#f43f5e;font-family:monospace;">${esc(a.error)}</div>` : ''}
                  ${a.js ? `<pre class="lp-code" style="margin:0;padding:8px;max-height:150px;overflow:auto;font-size:11px;white-space:pre-wrap;">${esc(a.js)}</pre>` : ''}
                </div>` : ''}
            `}
          </div>
          <div class="lp-foot">
            <button type="button" class="lp-btn" data-act="refresh-dimension">Refresh</button>
            <button type="button" class="lp-btn accent" data-act="run-dim-analyze" ${state.dimAnalyzing ? 'disabled' : ''}>${state.dimAnalyzing ? 'Compiling…' : '⚡ Analyze & Compile to JS'}</button>
          </div>
        </div>`;
    }

        root.innerHTML = `
      ${panelHtml}
      <div class="lp-dock ${state.dockDragging ? 'dragging' : 'snapping'}"
           data-part="floating-dock"
           data-edge="${state.dockEdge}"
           data-orientation="${(state.dockEdge === 'left' || state.dockEdge === 'right') ? 'vertical' : 'horizontal'}"
           data-handle-side="${state.dockRatio >= 0.5 ? 'end' : 'start'}"
           role="toolbar"
           aria-label="Loom Pin Toolbar">
        <div class="lp-handle" data-part="dock-handle" data-act="drag-handle" title="Drag or flick to throw to any edge" aria-label="Move toolbar">
          <svg viewBox="0 0 12 16" width="10" height="14" fill="currentColor" aria-hidden="true">
            <circle cx="3.5" cy="3" r="1.3"/><circle cx="8.5" cy="3" r="1.3"/>
            <circle cx="3.5" cy="8" r="1.3"/><circle cx="8.5" cy="8" r="1.3"/>
            <circle cx="3.5" cy="13" r="1.3"/><circle cx="8.5" cy="13" r="1.3"/>
          </svg>
        </div>
        <button type="button" class="lp-dock-btn icon-only ${state.picking ? 'picking' : 'primary'}" data-act="pick" title="${state.picking ? 'Picking element… (Esc to cancel)' : 'Pin element (Alt+P)'}" aria-label="Pin">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
            <circle cx="12" cy="12" r="3"/><path d="M12 2v4m0 12v4M2 12h4m12 0h4"/>
          </svg>
        </button>
        ${batchCount > 0 ? `
          <button type="button" class="lp-dock-btn icon-only" data-act="toggle-batch" title="Batch queue (${batchCount})" aria-label="Batch">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
              <polygon points="12 2 2 7 12 12 22 7 12 2"/><polyline points="2 17 12 22 22 17"/><polyline points="2 12 12 17 22 12"/>
            </svg>
            <span class="lp-dot-badge">${batchCount}</span>
          </button>` : ''}
        <button type="button" class="lp-dock-btn icon-only" data-act="toggle-dimension" title="Enchant Dimension (ANF + JS Compiler)" aria-label="Dimension">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
            <path d="M12 3l2.2 6.8L21 12l-6.8 2.2L12 21l-2.2-6.8L3 12l6.8-2.2L12 3z"/>
          </svg>
        </button>
        <button type="button" class="lp-dock-btn icon-only" data-act="toggle-history" title="History & live status (Alt+H)" aria-label="History">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
            <circle cx="12" cy="12" r="9"/><polyline points="12 7 12 12 15 15"/>
          </svg>
          ${activeHistCount > 0 ? `<span class="lp-dot-badge" style="background:var(--lp-accent);color:#06231e;">${activeHistCount}</span>` : ''}
        </button>
      </div>
    `;

    // Bind events inside Shadow DOM
    const ta = root.querySelector('.lp-textarea');
    if (ta) {
      ta.addEventListener('input', (e) => { state.note = e.target.value; });
      ta.addEventListener('keydown', (e) => {
        if ((e.metaKey || e.ctrlKey) && e.key === 'Enter') {
          e.preventDefault();
          sendCurrent(e.shiftKey || state.autoLaunch);
        } else if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'b') {
          e.preventDefault();
          addCurrentToBatch();
        }
      });
    }

    root.querySelectorAll('[data-tag]').forEach((btn) => {
      btn.addEventListener('click', () => {
        state.tag = btn.getAttribute('data-tag');
        render();
      });
    });

    root.querySelectorAll('[data-remove]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const idx = Number(btn.getAttribute('data-remove'));
        state.batch.splice(idx, 1);
        render();
      });
    });

    root.querySelectorAll('[data-reply-input]').forEach((inp) => {
      const tid = inp.getAttribute('data-reply-input');
      inp.addEventListener('input', (e) => { state.replyDrafts[tid] = e.target.value; });
      inp.addEventListener('keydown', (e) => {
        if (e.key === 'Enter') {
          e.preventDefault();
          replyToThread(tid, state.replyDrafts[tid]);
        }
      });
    });

    root.querySelectorAll('[data-reply-send]').forEach((btn) => {
      const tid = btn.getAttribute('data-reply-send');
      btn.addEventListener('click', () => replyToThread(tid, state.replyDrafts[tid]));
    });

    const harnessSel = root.querySelector('[data-act="harness"]');
    if (harnessSel) {
      harnessSel.addEventListener('change', (e) => {
        state.harness = e.target.value;
        render();
      });
    }

    const autoCb = root.querySelector('[data-act="auto-launch"]');
    if (autoCb) {
      autoCb.addEventListener('change', (e) => {
        state.autoLaunch = e.target.checked;
        render();
      });
    }

    const onAct = (act, fn) => {
      const el = root.querySelector(`[data-act="${act}"]`);
      if (el) el.addEventListener('click', fn);
    };
    const dimTa = root.querySelector('[data-act="dim-source"]');
    if (dimTa) {
      dimTa.addEventListener('input', (e) => { state.dimSource = e.target.value; });
    }
    onAct('toggle-dimension', () => {
      if (state.panel === 'dimension') {
        state.panel = null;
        render();
      } else {
        state.panel = 'dimension';
        state.picking = false;
        loadDimension();
      }
    });
    onAct('refresh-dimension', () => loadDimension());

    // Apply current edge/position immediately after render
    positionDockAndPanel();

    // Force-responsive drag & throw via Enchant-compiled loom.motif.dock physics
    const handleEl = root.querySelector('[data-act="drag-handle"]');
    const dockEl = root.querySelector('.lp-dock');
    if (handleEl && dockEl) {
      handleEl.addEventListener('pointerdown', (e) => {
        if (e.button !== 0) return;
        e.preventDefault();
        e.stopPropagation();
        const rect = dockEl.getBoundingClientRect();
        const offX = e.clientX - rect.left;
        const offY = e.clientY - rect.top;
        let lastX = e.clientX, lastY = e.clientY, lastT = performance.now();
        let vx = 0, vy = 0;

        state.dockDragging = true;
        state.dockDragPos = { left: rect.left, top: rect.top };
        dockEl.classList.remove('snapping');
        dockEl.classList.add('dragging');
        handleEl.setPointerCapture(e.pointerId);

        const onMove = (ev) => {
          const now = performance.now();
          const dt = Math.max(1, now - lastT);
          const ivx = (ev.clientX - lastX) / dt;
          const ivy = (ev.clientY - lastY) / dt;
          // Smooth exponential moving average for responsive throw feel
          vx = vx * 0.55 + ivx * 0.45;
          vy = vy * 0.55 + ivy * 0.45;
          lastX = ev.clientX; lastY = ev.clientY; lastT = now;

          const maxL = Math.max(DOCK_MARGIN, window.innerWidth - rect.width - DOCK_MARGIN);
          const maxT = Math.max(DOCK_MARGIN, window.innerHeight - rect.height - DOCK_MARGIN);
          const nl = Math.max(4, Math.min(maxL + DOCK_MARGIN - 4, ev.clientX - offX));
          const nt = Math.max(4, Math.min(maxT + DOCK_MARGIN - 4, ev.clientY - offY));
          state.dockDragPos = { left: nl, top: nt };
          dockEl.style.left = `${Math.round(nl)}px`;
          dockEl.style.top = `${Math.round(nt)}px`;
        };

        const onUp = (ev) => {
          handleEl.removeEventListener('pointermove', onMove);
          handleEl.removeEventListener('pointerup', onUp);
          handleEl.removeEventListener('pointercancel', onUp);
          try { handleEl.releasePointerCapture(ev.pointerId); } catch (_) {}

          const phys = dockPhysics();
          const vw = window.innerWidth;
          const vh = window.innerHeight;
          const cur = state.dockDragPos || { left: rect.left, top: rect.top };
          const curW = rect.width || 116;
          const curH = rect.height || 40;
          // If pointer stopped >90ms before release, zero out throw velocity
          if (performance.now() - lastT > 90) { vx = 0; vy = 0; }
          const speed = Math.hypot(vx, vy);
          const horizon = speed > 0.35 ? 210 : 120;
          const projL = phys.project_pos(cur.left, vx, horizon, DOCK_MARGIN, Math.max(DOCK_MARGIN, vw - curW - DOCK_MARGIN));
          const projT = phys.project_pos(cur.top, vy, horizon, DOCK_MARGIN, Math.max(DOCK_MARGIN, vh - curH - DOCK_MARGIN));
          const cx = projL + curW * 0.5;
          const cy = projT + curH * 0.5;
          const edgeIdx = phys.snap_edge(cx, cy, vw, vh);
          const nextEdge = EDGE_NAMES[edgeIdx] || 'bottom';
          const isVert = phys.edge_orientation(edgeIdx) === 1;

          state.dockEdge = nextEdge;
          state.dockSnapMs = phys.throw_duration_ms(speed);
          // Store normalized ratio along the target edge
          if (isVert) {
            const spanY = Math.max(1, vh - curH - DOCK_MARGIN * 2);
            state.dockRatio = Math.max(0.02, Math.min(0.98, (projT - DOCK_MARGIN) / spanY));
          } else {
            const spanX = Math.max(1, vw - curW - DOCK_MARGIN * 2);
            state.dockRatio = Math.max(0.02, Math.min(0.98, (projL - DOCK_MARGIN) / spanX));
          }

          state.dockDragging = false;
          state.dockDragPos = null;
          saveDock();
          dockEl.classList.remove('dragging');
          dockEl.classList.add('snapping');
          dockEl.setAttribute('data-edge', nextEdge);
          dockEl.setAttribute('data-orientation', isVert ? 'vertical' : 'horizontal');
          dockEl.setAttribute('data-handle-side', state.dockRatio >= 0.5 ? 'end' : 'start');
          positionDockAndPanel();
        };

        handleEl.addEventListener('pointermove', onMove);
        handleEl.addEventListener('pointerup', onUp);
        handleEl.addEventListener('pointercancel', onUp);
      });
    }
    onAct('run-dim-analyze', () => analyzeDimensionSource());
        onAct('pick', () => {
      state.picking = !state.picking;
      if (state.picking) state.panel = null;
      state.hovered = null;
      render();
    });
    onAct('repick', () => {
      state.picking = true;
      state.panel = null;
      state.hovered = null;
      render();
    });
    onAct('toggle-batch', () => {
      state.panel = state.panel === 'batch' ? null : 'batch';
      render();
    });
    onAct('toggle-history', () => {
      state.panel = state.panel === 'history' ? null : 'history';
      render();
      if (state.panel === 'history') fetchHistory(false);
    });
    onAct('refresh-history', () => fetchHistory(false));
    onAct('close', () => {
      state.panel = null;
      state.picking = false;
      render();
    });
    onAct('parent', () => {
      if (state.selected && state.selected.parentElement && state.selected.parentElement !== document.documentElement) {
        selectElement(state.selected.parentElement);
      }
    });
    onAct('recapture', async () => {
      const hint = buildSourceHint(state.selected || document.body);
      const label = cfg.can_view_source ? formatSrcShort(state.sourceInfo, hint.src) : window.location.pathname;
      state.capturing = true;
      state.captureError = null;
      preserveTextareaAndRender();
      try {
        const shot = await captureScreenshot(state.selected || document.body, state.batch.length + 1, label);
        if (isValidPngDataUrl(shot)) {
          state.screenshot = shot;
        } else {
          state.captureError = 'Could not capture PNG screenshot';
        }
      } catch (err) {
        state.captureError = err?.message || 'Capture failed';
      } finally {
        state.capturing = false;
        preserveTextareaAndRender();
      }
    });
    onAct('native-shot', captureNativeScreen);
    onAct('add-batch', addCurrentToBatch);
    onAct('send', () => sendCurrent(false));
    onAct('send-launch', () => sendCurrent(true));
    onAct('clear-batch', () => { state.batch = []; render(); });
    onAct('send-batch', () => sendBatch(false));
    onAct('launch-batch', () => sendBatch(true));
  };

  // ── Global Page Listeners (Picker & Shortcuts) ──
  document.addEventListener('pointermove', (e) => {
    if (!state.picking) return;
    const t = e.target;
    if (isOwnNode(t) || t.nodeType !== 1) return;
    if (state.hovered !== t) {
      state.hovered = t;
      renderHighlight();
    }
  }, true);

  document.addEventListener('click', (e) => {
    if (!state.picking) return;
    if (isOwnNode(e.target)) return;
    e.preventDefault();
    e.stopPropagation();
    selectElement(state.hovered || e.target);
  }, true);

  document.addEventListener('keydown', (e) => {
    if (e.altKey && !e.ctrlKey && !e.metaKey && e.key.toLowerCase() === 'p') {
      e.preventDefault();
      if (e.shiftKey) {
        state.panel = state.panel === 'batch' ? null : 'batch';
        state.picking = false;
      } else {
        state.picking = !state.picking;
        if (state.picking) state.panel = null;
      }
      render();
      return;
    }
    if (e.altKey && !e.ctrlKey && !e.metaKey && e.key.toLowerCase() === 'h') {
      e.preventDefault();
      state.panel = state.panel === 'history' ? null : 'history';
      state.picking = false;
      render();
      if (state.panel === 'history') fetchHistory(false);
      return;
    }
    if (state.picking) {
      if (e.key === 'Escape') {
        e.preventDefault();
        state.picking = false;
        state.hovered = null;
        render();
      } else if (e.key === '[' && state.hovered && state.hovered.parentElement && state.hovered.parentElement !== document.documentElement) {
        e.preventDefault();
        state.hovered = state.hovered.parentElement;
        renderHighlight();
      } else if (e.key === ']' && state.hovered && state.hovered.firstElementChild) {
        e.preventDefault();
        state.hovered = state.hovered.firstElementChild;
        renderHighlight();
      } else if (e.key === 'Enter' && state.hovered) {
        e.preventDefault();
        selectElement(state.hovered);
      }
    } else if (state.panel && e.key === 'Escape') {
      state.panel = null;
      render();
    }
  }, true);

  // ── Programmatic Hook ──
  window.__loomPin = {
    getState: () => ({
      config: state.config,
      picking: state.picking,
      panel: state.panel,
      tag: state.tag,
      harness: state.harness,
      autoLaunch: state.autoLaunch,
      sourceInfo: state.sourceInfo,
      hasScreenshot: Boolean(state.screenshot && state.screenshot.startsWith('data:image/png;base64,')),
      screenshotBytes: state.screenshot ? state.screenshot.length : 0,
      batchCount: state.batch.length,
      historyCount: state.history.length,
      history: state.history,
      status: state.status
    }),
    pick: () => { state.picking = true; state.panel = null; render(); },
    openHistory: () => { state.panel = 'history'; state.picking = false; render(); return fetchHistory(false); },
    fetchHistory,
    replyToThread,
    selectElement,
    setNote: (text) => { state.note = String(text || ''); render(); },
    setTag: (t) => { state.tag = t; render(); },
    setHarness: (h) => { state.harness = h; render(); },
    addToBatch: addCurrentToBatch,
    sendNow: (opts = {}) => sendCurrent(Boolean(opts.launch)),
    sendBatch: (opts = {}) => sendBatch(Boolean(opts.launch))
  };

  // Boot once config confirms viewer authorization
  fetchConfig().then((cfg) => {
    if (cfg && cfg.ok) {
      render();
      fetchHistory(true);
    }
  });
})();
