// One view per count or selection stream. Feed serialized, authenticated
// worker results, including errors, with the position of the input frame.
export function projectionView(element, format = JSON.stringify) {
  const page = element.ownerDocument;
  const win = page.defaultView;
  let timer, position = 0, closed = false;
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
    clear();
    page.removeEventListener('visibilitychange', check);
    win.removeEventListener('pagehide', close);
  }

  clear();
  page.addEventListener('visibilitychange', check);
  win.addEventListener('pagehide', close);
  return {
    close,
    apply(next, result) {
      if (closed) return;
      if (!Number.isSafeInteger(next) || next <= 0) return close();
      if (next === position && result?.error) return clear();
      if (next <= position) return check();
      position = next;
      clear();
      if (!result || result.error || result.position !== next ||
          !Number.isSafeInteger(result.until) || !Array.isArray(result.rows)) return;
      until = result.until;
      // A backward wall-clock adjustment must not extend a running timer.
      deadline = win.performance.now() + (until - Date.now());
      if (remaining() <= 0) return clear();
      const text = format(result.rows);
      if (closed || position !== next || remaining() <= 0) return;
      element.textContent = text;
      check();
    }
  };
}
