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
function apply(state, msg) {
  if (state?.revoked || msg.op === 'revoke') return {revoked: true};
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
        if (msg.op !== 'read') store.put(state, stream);
      } catch (e) {
        error = e.message;
        tx.abort();
      }
    };
    tx.onabort = () => reply({error: error || 'storage'});
    tx.oncomplete = () => {
      if (state.revoked || Date.now() >= state.until) return reply({error: 'unavailable'});
      const rows = Array.from(state.rows, ([id, value]) => [id, state.drafts.get(id) ?? value]);
      reply({position: state.position, rows, pending: [...state.drafts], conflicts: [...state.conflicts]});
    };
  } catch { reply({error: 'storage'}); }
};
