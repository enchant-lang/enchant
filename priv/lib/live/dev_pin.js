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
    panel: null, // null | 'compose' | 'batch'
    hovered: null,
    selected: null,
    sourceInfo: null,
    screenshot: null,
    tag: 'fix',
    note: '',
    harness: 'Agy',
    autoLaunch: false,
    busy: false,
    status: '',
    statusKind: '',
    batch: [], // [{ id, element, selector, url, viewport, tag, note, sourceInfo, src, sourceHint, screenshot, rect }]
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
        c.width = Math.min(node.naturalWidth, 640);
        c.height = Math.min(node.naturalHeight, 480);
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
      ctx.roundRect(rx, ry, rw, rh, 6);
      ctx.fill();
      ctx.stroke();

      // Numbered pin badge on top-left corner of target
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

    // Crisp bottom source-map ribbon
    if (footerText) {
      const barH = 28;
      ctx.save();
      ctx.fillStyle = 'rgba(14, 20, 27, 0.92)';
      ctx.fillRect(0, h - barH, w, barH);
      ctx.fillStyle = '#6ee1cc';
      ctx.fillRect(0, h - barH, w, 1.5);
      ctx.fillStyle = '#eaf0f5';
      ctx.font = '600 12px monospace';
      ctx.textAlign = 'left';
      ctx.textBaseline = 'middle';
      ctx.fillText(footerText.slice(0, 96), 10, h - barH / 2 + 0.5);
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
          const fs = Math.max(10, Math.min(24, parseFloat(cs.fontSize || '14') * scale));
          ctx.font = `${cs.fontWeight || '400'} ${fs}px sans-serif`;
          ctx.textBaseline = 'top';
          ctx.fillText(txt.slice(0, 64), x + 4, y + 4, Math.max(20, rw - 8));
        }
      }
    }
  };

  const captureScreenshot = async (targetEl, pinNumber, srcLabel) => {
    const vw = Math.max(320, window.innerWidth || 1024);
    const vh = Math.max(240, window.innerHeight || 768);
    const rect = targetEl && targetEl !== document.body ? targetEl.getBoundingClientRect() : null;

    // Frame a contextual region around the element (so surrounding UI is visible)
    let cropX = 0, cropY = 0, cropW = vw, cropH = vh;
    if (rect && rect.width > 0 && rect.height > 0) {
      const padX = Math.max(120, rect.width * 0.45);
      const padY = Math.max(96, rect.height * 0.65);
      cropX = Math.max(0, Math.floor(rect.left - padX));
      cropY = Math.max(0, Math.floor(rect.top - padY));
      cropW = Math.min(vw - cropX, Math.ceil(rect.width + padX * 2));
      cropH = Math.min(vh - cropY, Math.ceil(rect.height + padY * 2));
      cropW = Math.max(Math.min(vw, 480), cropW);
      cropH = Math.max(Math.min(vh, 300), cropH);
    }

    const maxOutW = 920;
    const maxOutH = 600;
    const scale = Math.min(1.5, maxOutW / cropW, maxOutH / cropH);
    const outW = Math.max(240, Math.round(cropW * scale));
    const outH = Math.max(160, Math.round(cropH * scale) + 28);

    const canvas = document.createElement('canvas');
    canvas.width = outW;
    canvas.height = outH;
    const ctx = canvas.getContext('2d');
    const footer = `📍 #${pinNumber || 1}  ${elementLabel(targetEl)}  ·  ${srcLabel || window.location.pathname}`;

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
        // Verify testCanvas is untainted before copying onto main canvas
        testCanvas.toDataURL('image/png');
        ctx.drawImage(testCanvas, 0, 0);
        svgRendered = true;
      }
    } catch (_) {
      svgRendered = false;
    }

    if (!svgRendered) {
      renderFallbackWireframe(ctx, outW, outH - 28, cropX, cropY, scale, targetEl);
    }

    drawOverlayBadges(ctx, outW, outH, rect, cropX, cropY, scale, pinNumber, footer);
    return canvas.toDataURL('image/png');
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
      const scale = Math.min(1, 1080 / video.videoWidth);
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
        state.autoLaunch = Boolean(data.auto_launch);
        return data;
      }
    } catch (_) {}
    return null;
  };

  const fetchSource = async (hint) => {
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

  const sendPinsPayload = async (pins, { launch = false, sendInbox = true, title = '' } = {}) => {
    state.busy = true;
    state.status = launch ? `Sending & launching ${state.harness}…` : 'Sending to Work Inbox…';
    state.statusKind = '';
    render();
    try {
      const res = await fetch(launch && !sendInbox ? '/__loom-pin/launch' : '/__loom-pin/send', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'X-Loom-Pin': '1' },
        body: JSON.stringify({
          pins,
          launch,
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
          : `Sent ${pins.length > 1 ? pins.length + ' pins' : 'pin'} to #${data.topics[0]}`;
        state.status = msg;
        state.statusKind = 'ok';
        state.panel = null;
        state.note = '';
        render();
        showToast(msg, false);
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

  const selectElement = async (el) => {
    state.picking = false;
    state.hovered = null;
    state.selected = el || document.body;
    state.panel = 'compose';
    state.status = '';
    state.statusKind = '';
    state.sourceInfo = null;
    state.screenshot = null;
    render();

    const hint = buildSourceHint(state.selected);
    const pinNum = state.batch.length + 1;
    const [srcInfo, shot] = await Promise.all([
      fetchSource(hint),
      captureScreenshot(state.selected, pinNum, formatSrcShort(null, hint.src))
    ]);
    state.sourceInfo = srcInfo;
    // Re-stamp screenshot with resolved file:line if exact/indexed source was found
    if (srcInfo && srcInfo.found && !hint.src) {
      state.screenshot = await captureScreenshot(state.selected, pinNum, formatSrcShort(srcInfo, null));
    } else {
      state.screenshot = shot;
    }
    render();
    const ta = shadow.querySelector('.lp-textarea');
    if (ta) ta.focus();
  };

  const addCurrentToBatch = () => {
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

  const sendCurrent = async (launch) => {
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

  // ── Escape HTML Helper ──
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
    const { src } = findNearestSrc(target);
    hud.innerHTML = `
      <div class="lp-hud-top">
        <span>${esc(elementLabel(target))}</span>
        <span class="lp-hud-dims">${Math.round(r.width)}×${Math.round(r.height)}</span>
      </div>
      <div class="lp-hud-src">${esc(src ? formatSrcShort(null, src) : 'Click to inspect & resolve .bl source')}</div>
      <div class="lp-hud-hint">Click pin · [ / ] parent/child · Esc cancel</div>
    `;
    const hudH = 66;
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

    const cfg = state.config || { project: 'Enchant', topic: 'pin/app', harnesses: ['Agy', 'Claude', 'Codex'], can_launch: true };
    const batchCount = state.batch.length;

    let panelHtml = '';
    if (state.panel === 'compose') {
      const hint = buildSourceHint(state.selected || document.body);
      const srcLine = formatSrcShort(state.sourceInfo, hint.src);
      const snippet = state.sourceInfo && state.sourceInfo.found && Array.isArray(state.sourceInfo.snippet)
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
        : `<div class="lp-shot-wrap" style="height:64px;color:var(--lp-muted);font-size:12px;">Capturing screenshot…</div>`;

      panelHtml = `
        <div class="lp-panel" role="dialog" aria-label="Loom Pin">
          <div class="lp-head">
            <div class="lp-brand">
              <span class="lp-dot"></span>
              <span class="lp-proj">${esc(cfg.project)}</span>
              <span class="lp-meta-pill">#${esc(cfg.topic)}</span>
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
              <select class="lp-select" data-act="harness" aria-label="Session harness">
                ${(cfg.harnesses || ['Agy', 'Claude', 'Codex']).map((h) => `<option value="${esc(h)}"${state.harness === h ? ' selected' : ''}>⚡ ${esc(h)}</option>`).join('')}
              </select>
            </div>
            <textarea class="lp-textarea" placeholder="What should change here? (⌘↵ inbox · ⌘⇧↵ inbox + launch · ⌘B batch)">${esc(state.note)}</textarea>
            <div class="lp-row">
              <label class="lp-toggle">
                <input type="checkbox" data-act="auto-launch"${state.autoLaunch ? ' checked' : ''}/>
                <span>Auto-launch ${esc(state.harness)} (${esc(cfg.via || 'dev')})</span>
              </label>
              ${state.status ? `<span class="lp-status ${state.statusKind}">${esc(state.status)}</span>` : ''}
            </div>
          </div>
          <div class="lp-foot">
            <button type="button" class="lp-btn" data-act="add-batch" ${state.busy ? 'disabled' : ''}>+ Batch${batchCount ? ` (${batchCount})` : ''}</button>
            <div style="display:flex;gap:6px;">
              <button type="button" class="lp-btn accent" data-act="send" ${state.busy ? 'disabled' : ''}>Send to Inbox</button>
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
              <span class="lp-proj">Batch Queue (${batchCount})</span>
              <span class="lp-meta-pill">${esc(cfg.project)}</span>
            </div>
            <button type="button" class="lp-close" data-act="close" aria-label="Close">×</button>
          </div>
          <div class="lp-body">
            ${batchCount === 0
              ? `<div style="color:var(--lp-muted);font-size:12.5px;padding:12px 0;">No pins queued yet. Click <strong>Pin</strong> to pick elements and queue them into a single session.</div>`
              : state.batch.map((item, i) => `
                  <div class="lp-batch-item">
                    <span class="lp-batch-num">${i + 1}</span>
                    ${item.screenshot ? `<img class="lp-batch-thumb" src="${item.screenshot}" alt="Pin ${i + 1}"/>` : ''}
                    <div class="lp-batch-text">
                      <div class="lp-batch-note">[${esc(item.tag)}] ${esc(item.note || item.element)}</div>
                      <div class="lp-batch-src">${esc(formatSrcShort(item.sourceInfo, item.src))}</div>
                    </div>
                    <button type="button" class="lp-close" data-remove="${i}" aria-label="Remove">×</button>
                  </div>`).join('')}
            <div class="lp-row">
              <button type="button" class="lp-mini-btn" data-act="repick">+ Pick another element</button>
              <select class="lp-select" data-act="harness" aria-label="Session harness">
                ${(cfg.harnesses || ['Agy', 'Claude', 'Codex']).map((h) => `<option value="${esc(h)}"${state.harness === h ? ' selected' : ''}>⚡ ${esc(h)}</option>`).join('')}
              </select>
            </div>
            ${state.status ? `<div class="lp-status ${state.statusKind}">${esc(state.status)}</div>` : ''}
          </div>
          <div class="lp-foot">
            <button type="button" class="lp-btn" data-act="clear-batch" ${batchCount === 0 || state.busy ? 'disabled' : ''}>Clear</button>
            <div style="display:flex;gap:6px;">
              <button type="button" class="lp-btn accent" data-act="send-batch" ${batchCount === 0 || state.busy ? 'disabled' : ''}>Send Batch</button>
              ${cfg.can_launch ? `<button type="button" class="lp-btn launch" data-act="launch-batch" ${batchCount === 0 || state.busy ? 'disabled' : ''}>⚡ 1 Session (${batchCount})</button>` : ''}
            </div>
          </div>
        </div>`;
    }

    root.innerHTML = `
      ${panelHtml}
      <div class="lp-dock" role="toolbar" aria-label="Loom Pin Dev Toolbar">
        <button type="button" class="lp-dock-btn ${state.picking ? 'picking' : 'primary'}" data-act="pick">
          <span>${state.picking ? '◎ Picking…' : '📍 Pin'}</span>
          <span class="lp-kbd">⌥P</span>
        </button>
        ${batchCount > 0 ? `
          <button type="button" class="lp-dock-btn" data-act="toggle-batch">
            <span>Batch</span>
            <span class="lp-count-badge">${batchCount}</span>
          </button>` : ''}
        <button type="button" class="lp-dock-btn" data-act="page-pin" title="Pin whole page">
          <span>Page</span>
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
    onAct('page-pin', () => selectElement(document.body));
    onAct('toggle-batch', () => {
      state.panel = state.panel === 'batch' ? null : 'batch';
      render();
    });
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
      state.screenshot = await captureScreenshot(state.selected || document.body, state.batch.length + 1, formatSrcShort(state.sourceInfo, hint.src));
      render();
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

  // ── Programmatic Hook (useful for E2E tests & power users) ──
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
      status: state.status
    }),
    pick: () => { state.picking = true; state.panel = null; render(); },
    selectElement,
    setNote: (text) => { state.note = String(text || ''); render(); },
    setTag: (t) => { state.tag = t; render(); },
    setHarness: (h) => { state.harness = h; render(); },
    addToBatch: addCurrentToBatch,
    sendNow: (opts = {}) => sendCurrent(Boolean(opts.launch)),
    sendBatch: (opts = {}) => sendBatch(Boolean(opts.launch))
  };

  // Boot once config confirms dev viewer authorization
  fetchConfig().then((cfg) => {
    if (cfg && cfg.ok) render();
  });
})();
