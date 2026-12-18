// Positions 0 and 1 supply the mills. Position 2 is the bell.
// Each link is a finite conveyor. Slots are ordered from sender to receiver.
function newValley() {
  const valley = {
    nodes: level.nodes.slice(),
    lanes: [],
    heat: { 3: 0 },
    tick: 0,
    tuning: false,
    gates: { 3: 0, 4: 2 },
    pairs: 0,
    total: 0,
    arrivals: [],
    won: false,
    turns: [0, 0],
  }
  link(valley, 0, 3)
  return valley
}
function link(s, a, b) {
  if (a > b) [a, b] = [b, a]
  if (a >= 3 || b < 3 || !s.nodes[b]) return false
  if (a === 2) [a, b] = [b, a]
  if (s.lanes.some((l) => l.a === a && l.b === b)) return false
  const [x, y] = s.nodes[a],
    [u, v] = s.nodes[b]
  const length = Math.abs(x - u) + Math.abs(y - v)
  s.lanes.push({ a, b, kind: Math.min(a, b), slots: Array(length).fill(false) })
  return true
}
function place(s, site) {
  if (s.total < level.unlock || s.nodes[4] || !level.sites[site]) return false
  s.nodes.push(level.sites[site])
  s.heat[4] = 0
  return true
}
function ports(s, id) {
  return [0, 1, 2].map((k) =>
    s.lanes.find((l) => l.kind === k && (l.a === id || l.b === id)),
  )
}
function step(s) {
  s.tick++
  const events = []
  for (const lane of s.lanes) {
    const q = lane.slots
    if (
      lane.b === 2 &&
      q.at(-1) &&
      s.tick % level.cycle.length === s.gates[lane.a]
    ) {
      q[q.length - 1] = false
      s.total++
      s.arrivals.push(s.tick)
      events.push(2)
    }
    for (let i = q.length - 1; i > 0; i--) {
      if (!q[i] && q[i - 1]) {
        q[i] = true
        q[i - 1] = false
      }
    }
  }
  for (let id = 3; id < s.nodes.length; id++) {
    const [ore, dew, out] = ports(s, id)
    const mask =
      (ore?.slots.at(-1) ? 1 : 0) +
      (dew?.slots.at(-1) ? 2 : 0) +
      (out && !out.slots[0] ? 4 : 0)
    const action = level.cycle[s.heat[id]][mask]
    s.heat[id] = action.next
    if (action.fire) {
      for (const l of [ore, dew]) l.slots[l.slots.length - 1] = false
      out.slots[0] = true
      events.push(id)
    }
  }
  // One pulse every other beat. A blocked branch yields its turn.
  if (s.tick % 2 === 0)
    for (const k of [0, 1]) {
      const paths = s.lanes.filter((l) => l.a === k)
      for (let i = 0; i < paths.length; i++) {
        const j = (s.turns[k] + i) % paths.length
        if (paths[j].slots[0]) continue
        paths[j].slots[0] = true
        s.turns[k] = (j + 1) % paths.length
        break
      }
    }
  s.arrivals = s.arrivals.filter((t) => s.tick - t < level.window)
  if (s.arrivals.length >= level.target) s.tuning = true
  if (events.filter((id) => id === 2).length === 2) s.pairs++
  if (s.pairs >= level.chords) s.won = true
  return events
}
