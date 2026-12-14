// One view per count or selection stream. Pass authenticated frames to begin
// before dispatch. Complete its callback with the matching worker result.
export function projectionView(element, format = JSON.stringify) {
  const page = element.ownerDocument;
  const win = page.defaultView;
  let timer, pending, position = 0, closed = false;
  let until = 0, deadline = 0;

  function clear() {
    win.clearTimeout(timer);
    timer = undefined;
    until = deadline = 0;
    element.textContent = '';
  }

  function remaining() {
    return Math.min(until - Date.now(), deadline - win.performance.now());
  }

  function check() {
    win.clearTimeout(timer);
    const ms = remaining();
    if (ms <= 0) clear();
    else timer = win.setTimeout(check, Math.min(Math.ceil(ms), 2147483647));
  }

  function close() {
    closed = true;
    pending = undefined;
    clear();
    page.removeEventListener('visibilitychange', check);
    win.removeEventListener('pagehide', close);
  }

  // Reserve the position as soon as its authenticated frame arrives.
  // A withdrawal must take effect even if the worker never replies.
  function begin(frame) {
    const ignore = () => {};
    if (closed) return ignore;
    const next = frame?.position;
    if (!Number.isSafeInteger(next) || next <= 0) {
      close();
      return ignore;
    }
    if (next < position) {
      check();
      return ignore;
    }
    const expires = frame.until;
    const now = Date.now();
    const valid = (frame.kind === 'snapshot' || frame.kind === 'delta') &&
      Number.isSafeInteger(expires) && expires > now;
    if (!valid) {
      position = next;
      pending = undefined;
      clear();
      return ignore;
    }
    if (next === position) {
      check();
      return ignore;
    }
    position = next;
    const limit = win.performance.now() + (expires - now);
    // An outstanding replacement may shorten the old display, never extend it.
    until = Math.min(until, expires);
    deadline = Math.min(deadline, limit);
    check();
    function finish(result) {
      if (closed || pending !== finish || position !== next) return;
      pending = undefined;
      clear();
      if (!result || result.error || result.position !== next ||
          result.until !== expires || !Array.isArray(result.rows)) return;
      until = expires;
      deadline = limit;
      if (remaining() <= 0) return clear();
      const text = format(result.rows);
      if (closed || position !== next || remaining() <= 0) return;
      element.textContent = text;
      check();
    }
    pending = finish;
    return finish;
  }

  clear();
  page.addEventListener('visibilitychange', check);
  win.addEventListener('pagehide', close);
  return {
    close,
    begin,
    // Compatibility for serialized results without an outstanding frame.
    apply(next, result) {
      begin({position:next, kind:result?.error ? 'clear' : 'snapshot', until:result?.until})(result);
    }
  };
}
