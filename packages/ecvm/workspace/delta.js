// ecwm scene metadata + DEFLATE-raw Wayland damage rectangles.
function desktop(canvas, url, status) {
  const ws = new WebSocket(url),
    surfaces = new Map(),
    ctx = canvas.getContext("2d");
  let scene,
    pending = Promise.resolve(),
    seen = false;
  ws.binaryType = "arraybuffer";
  const send = (s) => {
    if (ws.readyState === 1) ws.send(s);
  };
  ws.onopen = () => send("SYNC");
  const sync = setInterval(() => {
    if (!seen) send("SYNC");
  }, 500);
  ws.onclose = () => {
    clearInterval(sync);
    if (seen !== null) status("Disconnected · open Desktop to reconnect");
  };
  let single;
  function paint() {
    if (!scene) return;
    // Fit a single surface to the pane. Multiple windows use compositor coordinates.
    single = scene.windows.length === 1 ? scene.windows[0] : null;
    const surface = single && surfaces.get(single.id);
    const width = surface ? surface.width : scene.w;
    const height = surface ? surface.height : scene.h;
    if (canvas.width !== width || canvas.height !== height) {
      canvas.width = width;
      canvas.height = height;
    }
    if (surface) {
      ctx.drawImage(surface, 0, 0);
      return;
    }
    ctx.fillStyle = "#0a1323";
    ctx.fillRect(0, 0, canvas.width, canvas.height);
    for (const win of scene.windows) {
      const img = surfaces.get(win.id);
      if (img) {
        const scale = Math.min(win.w / img.width, win.h / img.height);
        const w = img.width * scale,
          h = img.height * scale;
        ctx.drawImage(
          img,
          win.x + (win.w - w) / 2,
          win.y + (win.h - h) / 2,
          w,
          h,
        );
      }
    }
  }
  async function frame(data) {
    if (typeof data === "string") {
      const msg = JSON.parse(data);
      if (msg.type === "scene") {
        scene = msg;
        paint();
      }
      return;
    }
    const v = new DataView(data),
      n = v.getUint8(1);
    if (v.getUint8(0) !== 1) return;
    const id = new TextDecoder().decode(new Uint8Array(data, 2, n));
    const [w, h, x, y, dw, dh] = Array.from({ length: 6 }, (_, i) =>
      v.getUint16(2 + n + 2 * i),
    );
    if (w * h > 16000000 || x + dw > w || y + dh > h)
      throw Error("Invalid surface");
    let img = surfaces.get(id);
    if (!img || img.width !== w || img.height !== h) {
      img = document.createElement("canvas");
      img.width = w;
      img.height = h;
      surfaces.set(id, img);
    }
    const stream = new Blob([data.slice(14 + n)])
      .stream()
      .pipeThrough(new DecompressionStream("deflate-raw"));
    const raw = new Uint8ClampedArray(await new Response(stream).arrayBuffer());
    img.getContext("2d").putImageData(new ImageData(raw, dw, dh), x, y);
    seen = true;
    paint();
    status("Wayland Delta  ·  " + w + " × " + h + "  ·  Live");
    canvas.dataset.live = "true";
  }
  ws.onmessage = (e) =>
    (pending = pending
      .then(() => frame(e.data))
      .catch((e) => status(String(e))));
  canvas.focus();
  canvas.onpointermove =
    canvas.onpointerdown =
    canvas.onpointerup =
      (e) => {
        if (e.type === "pointerdown") canvas.focus();
        send(
          "PTR " +
            Math.round(
              (single?.x || 0) +
                (e.offsetX * (single?.w || canvas.width)) / canvas.clientWidth,
            ) +
            " " +
            Math.round(
              (single?.y || 0) +
                (e.offsetY * (single?.h || canvas.height)) /
                  canvas.clientHeight,
            ) +
            " " +
            e.buttons,
        );
      };
  const keys = {
    Space: 57,
    Backspace: 14,
    Enter: 28,
    Tab: 15,
    ShiftLeft: 42,
    ShiftRight: 54,
    ControlLeft: 29,
    ArrowLeft: 105,
    ArrowRight: 106,
    ArrowUp: 103,
    ArrowDown: 108,
    Escape: 1,
    Period: 52,
    Comma: 51,
    Slash: 53,
    Minus: 12,
    Equal: 13,
  };
  for (const [letters, start] of [
    ["QWERTYUIOP", 16],
    ["ASDFGHJKL", 30],
    ["ZXCVBNM", 44],
    ["1234567890", 2],
  ])
    [...letters].forEach(
      (c, i) => (keys[(start === 2 ? "Digit" : "Key") + c] = start + i),
    );
  canvas.onkeydown = canvas.onkeyup = (e) => {
    if (!keys[e.code]) return;
    e.preventDefault();
    send(
      "KEY " +
        Number(e.type === "keydown") +
        " " +
        (e.key.length === 1 ? e.key.codePointAt(0) : 0) +
        " " +
        keys[e.code],
    );
  };
  return () => {
    clearInterval(sync);
    seen = null;
    ws.close();
  };
}

// labwc exports the complete Wayland output via WayVNC's WebSocket transport.
function connectLabwc(RFB, screen, url, status) {
  const client = new RFB(screen, url);
  client.scaleViewport = true;
  client.resizeSession = false;
  client.qualityLevel = 9;
  client.addEventListener("connect", () => {
    status("Wayland  ·  labwc  ·  Live");
    client.focus();
  });
  const closed = () => status("Disconnected · open Desktop to reconnect");
  client.addEventListener("disconnect", closed);
  return () => {
    client.removeEventListener("disconnect", closed);
    client.disconnect();
  };
}
