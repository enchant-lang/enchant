// Dedicated worker for bounded, host-approved [integer ID, string value] views.
// Only pass authenticated frames. One stream ID per authorization lifetime.
// IndexedDB is readable by this origin. Local edits are proposals, never grants.
const database = new Promise((resolve, reject) => {
  const req = indexedDB.open('enchant-datom-projections', 1);
  req.onupgradeneeded = () => req.result.createObjectStore('streams');
  req.onsuccess = () => resolve(req.result);
  req.onerror = () => reject(req.error);
});

const validValue = v => typeof v === 'string' && v.length <= 1024;
const validId = n => Number.isSafeInteger(n) && n >= 0;
// Read-only selections and counts have their own public sequence. A full replacement
// can cross a gap. Never apply a difference to a missing or expired base.
function projection(state, {op, kind, position, until, edits}) {
  if (state && !state[op]) throw Error('wrong-channel');
  if (op === 'selection' && kind !== 'snapshot') throw Error('invalid-frame');
  if (!validId(position) || position === 0 || !validId(until) ||
      !['snapshot', 'delta', 'clear'].includes(kind) ||
      !Array.isArray(edits) || edits.length > 64) throw Error('invalid-frame');
  const last = JSON.stringify([kind, position, until, edits]);
  const hidden = {[op]: true, position, until: 0};
  const now = Date.now();
  if (position < (state?.position ?? 0)) throw Error('position-mismatch');
  if (position === state?.position) {
    if (state.until === 0 || now >= state.until) return hidden;
    if (last !== state.last) throw Error('position-mismatch');
    return state;
  }
  if (kind === 'clear' || now >= until) return hidden;
  if (op === 'selection') {
    // Each frame replaces the whole selection. Omitted slots disappear.
    const rows = new Map(), seen = new Set();
    for (const edit of edits) {
      if (!Array.isArray(edit) || edit.length !== 2) throw Error('invalid-row');
      const [slot, value] = edit;
      if (!validId(slot) || slot > 2147483647 || seen.has(slot) ||
          (value !== null && value !== 'ready')) throw Error('invalid-row');
      seen.add(slot);
      if (value !== null) rows.set(slot, value);
    }
    return {selection: true, position, until, rows, last};
  }
  const delta = kind === 'delta';
  if (delta && (!state || now >= state.until || position !== state.position + 1))
    return hidden;
  const rows = new Map();
  let total = 0;
  for (const edit of edits) {
    if (!Array.isArray(edit) || edit.length !== 2) throw Error('invalid-row');
    const [slot, change] = edit;
    if (!validId(slot) || slot > 2147483647 || rows.has(slot) ||
        !Number.isSafeInteger(change) || Math.abs(change) > 64 ||
        (delta && !state.rows.has(slot))) throw Error('invalid-row');
    const value = (delta ? state.rows.get(slot) : 0) + change;
    if (value < 0 || value > 64) throw Error('invalid-row');
    rows.set(slot, value);
    total += value;
  }
  if (!rows.size || total > 64 || (delta && state.rows.size !== rows.size))
    throw Error('invalid-frame');
  return {[op]: true, position, until, rows, last};
}

function apply(state, msg) {
  if (state?.revoked || msg.op === 'revoke') return {revoked: true};
  if (msg.op === 'counts' || msg.op === 'selection') return projection(state, msg);
  if (state?.counts || state?.selection) {
    if (msg.op !== 'read') throw Error('read-only');
    if (Date.now() >= state.until)
      return {[state.counts ? 'counts' : 'selection']: true, position: state.position, until: 0};
    return state;
  }
  if (msg.op === 'frame') {
    const {position, edits, until} = msg;
    if (!validId(position) || !validId(until) || !Array.isArray(edits) || edits.length > 4096)
      throw Error('invalid-frame');
    const signature = JSON.stringify([position, edits, until]);
    if (state?.last === signature) return state;
    if (position !== (state?.position ?? 0) + 1) throw Error('position-mismatch');
    state ??= {rows: new Map(), drafts: new Map(), conflicts: new Set()};
    const seen = new Set();
    for (const edit of edits) {
      if (!Array.isArray(edit) || edit.length !== 2) throw Error('invalid-row');
      const [id, value] = edit;
      if (!validId(id) || seen.has(id) || (value !== null && !validValue(value)))
        throw Error('invalid-row');
      seen.add(id);
      if (value === null) {
        state.rows.delete(id);
        state.drafts.delete(id);
        state.conflicts.delete(id);
      } else {
        if (state.drafts.has(id)) {
          if (state.drafts.get(id) !== value) state.conflicts.add(id);
          state.drafts.delete(id);
        }
        state.rows.set(id, value);
      }
    }
    if (state.rows.size > 4096) throw Error('snapshot-limit');
    return Object.assign(state, {position, until, last: signature});
  }
  if (!state || Date.now() >= state.until) throw Error('unavailable');
  if (msg.op === 'edit') {
    if (!state.rows.has(msg.id) || !validValue(msg.value) || msg.position !== state.position)
      throw Error('stale-edit');
    state.drafts.set(msg.id, msg.value);
    state.conflicts.delete(msg.id);
  } else if (msg.op !== 'read') throw Error('unknown-operation');
  return state;
}

self.onmessage = async ({data: msg}) => {
  const {stream, request} = msg;
  const reply = result => postMessage({request, ...result});
  try {
    if (!validValue(stream) || !stream) throw Error('invalid-stream');
    const db = await database;
    const tx = db.transaction('streams', 'readwrite');
    const store = tx.objectStore('streams');
    const current = store.get(stream);
    let state, error;
    current.onsuccess = () => {
      try {
        state = apply(current.result, msg);
        if (msg.op !== 'read' || ((state.counts || state.selection) && !state.until)) store.put(state, stream);
      } catch (e) {
        error = e.message;
        tx.abort();
      }
    };
    tx.onabort = () => reply({error: error || 'storage'});
    tx.oncomplete = () => {
      if (state.revoked || Date.now() >= state.until) return reply({error: 'unavailable'});
      if (state.counts || state.selection)
        return reply({position: state.position, until: state.until, rows: [...state.rows]});
      const rows = Array.from(state.rows, ([id, value]) => [id, state.drafts.get(id) ?? value]);
      reply({position: state.position, rows, pending: [...state.drafts], conflicts: [...state.conflicts]});
    };
  } catch { reply({error: 'storage'}); }
};
