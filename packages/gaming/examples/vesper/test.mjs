import assert from 'node:assert/strict'
import { runInNewContext } from 'node:vm'
import { readFileSync } from 'node:fs'
import { execFileSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'
process.chdir(fileURLToPath(new URL('.', import.meta.url)))
const level = JSON.parse(
  execFileSync('../../../../bin/ec', ['run', 'score.ec']),
)
const { newValley, step, place, link } = runInNewContext(
  readFileSync('loom.js', 'utf8') + ';({newValley,step,place,link})',
  { level },
)
const run = (s, n) => {
  for (let t = 0; t < n; t++) step(s)
}
const s = newValley()
run(s, 40)
assert(s.lanes[0].slots.every(Boolean))
assert(!place(s, 0))
assert(!link(s, 0, 1))
assert(!link(s, 3, 0))
assert(link(s, 3, 1))
run(s, 40)
assert(s.lanes.every((l) => l.slots.every(Boolean)))
assert.equal(s.total, 0)
assert(link(s, 2, 3))
run(s, 100)
assert.equal(s.arrivals.length, 3)
assert(!s.tuning)
for (const i of level.sites.keys()) {
  for (const order of [
    [0, 1, 2],
    [0, 2, 1],
    [1, 0, 2],
    [1, 2, 0],
    [2, 1, 0],
    [2, 0, 1],
  ]) {
    for (let phase = 0; phase < 4; phase++) {
      const v = structuredClone(s)
      assert(place(v, i))
      assert(!place(v, i))
      for (const port of order) {
        run(v, phase)
        assert(link(v, 4, port))
      }
      run(v, 100)
      assert(v.tuning && !v.won)
      assert.equal(v.arrivals.length, 6)
      v.gates[4] = v.gates[3]
      run(v, 16)
      assert(v.won)
    }
  }
}
console.log(
  'Passed stalled inputs, closed exit, single-line limit and 96 two-line layouts/timings',
)
