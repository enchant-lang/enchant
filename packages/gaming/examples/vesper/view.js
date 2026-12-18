const $ = (id) => document.getElementById(id)
const names = ['Amber mine', 'Dew well', 'Bell tower', 'Foundry', 'Foundry II']
const colors = ['#ffbf48', '#71efff', '#fff3b8']
const stack = []
let s = newValley(),
  selected = null,
  paused = false,
  speed = 1,
  sound = false,
  ctx,
  error = ''
const running = () => !paused && !$('book').open && !document.hidden
function tone(hz, length) {
  if (!sound) return
  const t = ctx.currentTime
  for (const ratio of [1, 2.01, 3.86]) {
    const osc = ctx.createOscillator(),
      gain = ctx.createGain()
    osc.frequency.value = hz * ratio
    gain.gain.setValueAtTime(0.055 / ratio, t)
    gain.gain.exponentialRampToValueAtTime(0.0001, t + length / ratio)
    osc.connect(gain).connect(ctx.destination)
    osc.start(t)
    osc.stop(t + length)
  }
}
function edit(change) {
  const old = structuredClone(s)
  if (!change()) return false
  stack.push(old)
  selected = null
  error = ''
  tone(524, 0.45)
  rebuild()
  return true
}
function choose(i) {
  if (s.tuning) return
  error = ''
  if (selected === null || selected === i) selected = selected === i ? null : i
  else if (!edit(() => link(s, selected, i))) {
    error =
      'Choose a foundry and a source or tower. Existing threads stay connected.'
    selected = null
  }
  labels()
}
function point([x, y]) {
  return [x * 10, 15 + y * 17]
}
function button(pos, cl, click) {
  const b = document.createElement('button'),
    [x, y] = point(pos)
  b.className = cl
  b.style.left = x + '%'
  b.style.top = y + '%'
  b.onclick = click
  $('field').append(b)
  return b
}
function rebuild() {
  $('field')
    .querySelectorAll('button')
    .forEach((b) => b.remove())
  s.nodes.forEach((p, i) => {
    const b = button(p, 'node', () => choose(i))
    b.id = 'n' + i
    b.style.setProperty('--x', [0, 100 / 3, 100, 200 / 3, 200 / 3][i] + '%')
    b.innerHTML = '<i></i><b>' + names[i] + '<em></em></b>'
  })
  if (s.total >= level.unlock && !s.nodes[4])
    level.sites.forEach((p, i) => {
      const b = button(p, 'site', () => edit(() => place(s, i)))
      b.textContent =
        '+ ' +
        s.nodes
          .slice(0, 3)
          .reduce(
            (d, n) => d + Math.abs(n[0] - p[0]) + Math.abs(n[1] - p[1]),
            0,
          )
      b.title = 'Build here • total thread length'
    })
  routes()
  labels()
}
function set(id, t) {
  if ($(id).textContent !== t) $(id).textContent = t
}
function labels() {
  const expanded = s.total >= level.unlock
  const id = expanded && s.nodes[4] ? 4 : 3
  const missing = ports(s, id).findIndex((l) => !l)
  let from = missing === 2 ? id : missing,
    to = missing === 2 ? 2 : id
  let title, hint
  if (s.won) {
    title = 'The last lantern is home.'
    hint = 'Read Mara’s letter, or keep the bells ringing.'
  } else if (s.tuning) {
    title = 'Lower the bridge with two chords'
    hint = 'Match the release beats. Watch the labels under both foundries.'
  } else if (expanded && !s.nodes[4]) {
    title = 'Build a second foundry'
    hint =
      'One line makes 3 stars in 12 beats. We need 5. Pick a + site. Smaller numbers mean shorter lines.'
  } else if (missing >= 0) {
    title =
      'Link the ' +
      names[from].toLowerCase() +
      ' to the ' +
      names[to].toLowerCase()
    hint =
      'Tap each building once. One amber + one dew makes a star to guide 17 walkers home.'
  } else {
    title = expanded
      ? 'Light the high pass'
      : 'Ring the bell for the lost walkers'
    hint = expanded
      ? 'Both foundries share the mine and well. Deliver 5 stars in 12 beats.'
      : 'The line runs on its own. Three rings will wake the second foundry.'
  }
  if (selected !== null) {
    title = names[selected] + ' selected'
    hint =
      selected >= 3
        ? 'Choose a mine, well or tower. Select again to cancel.'
        : 'Choose a foundry to weave a thread. Select again to cancel.'
  }
  set(
    'chapter',
    s.won
      ? 'IV   ✦   Homecoming'
      : s.tuning
        ? 'III   ✦   The drawbridge'
        : expanded
          ? 'II   ✦   The high pass'
          : 'I   ✦   The silent road',
  )
  set('title', title)
  set('hint', error || hint)
  $('tuner').hidden = !s.tuning || s.won
  Array.from($('beats').children).forEach((b, i) => {
    b.setAttribute('aria-pressed', i === s.gates[4])
    b.classList.toggle('current', s.tick % 4 === i)
  })
  const progress = s.won
    ? 1
    : s.tuning
      ? 0.7 + s.pairs * 0.12
      : expanded
        ? 0.5
        : Math.min(0.35, s.total * 0.12)
  Array.from($('walk').children).forEach((lamp, i) => {
    lamp.style.left = progress * 68 + i * 1.9 + '%'
    lamp.style.top = 68 - 55 * progress + 9 * Math.sin(i * 0.6) + '%'
    lamp.hidden = !s.total
  })
  const count = s.tuning
    ? Math.min(s.pairs, level.chords)
    : expanded
      ? s.arrivals.length
      : s.total
  const goal = s.tuning ? level.chords : expanded ? level.target : level.unlock
  set(
    'count',
    count +
      ' / ' +
      goal +
      (s.tuning
        ? ' double strikes'
        : expanded
          ? ' stars in 12 beats'
          : ' bell strikes'),
  )
  $('rate').replaceChildren(
    ...Array.from({ length: goal }, (_, i) => {
      const dot = document.createElement('span')
      if (i < count) dot.className = 'lit'
      return dot
    }),
  )
  $('undo').disabled = !stack.length
  s.nodes.forEach((_, i) => {
    const b = $('n' + i)
    b.disabled = s.tuning
    b.classList.toggle('picked', selected === i)
    const guide =
      selected === null
        ? from
        : selected === from
          ? to
          : selected === to
            ? from
            : -1
    b.classList.toggle('guide', missing >= 0 && i === guide)
    const lanes = s.lanes.filter((l) => l.a === i)
    let status =
      lanes.length === 0
        ? 'Unlinked'
        : lanes.every((l) => l.slots[0])
          ? 'Full'
          : 'Flowing'
    if (i === 2) status = s.total ? s.total + ' strikes' : 'Silent'
    if (i >= 3) {
      const p = ports(s, i)
      const absent = p.findIndex((l) => !l)
      status =
        absent >= 0
          ? ['Needs amber', 'Needs dew', 'Link to bell'][absent]
          : s.heat[i]
            ? 'Forging · ' + s.heat[i]
            : !p[0].slots.at(-1)
              ? 'Awaiting amber'
              : !p[1].slots.at(-1)
                ? 'Awaiting dew'
                : 'Ready'
    }
    if (s.tuning && i >= 3) status = 'Beat ' + (s.gates[i] + 1)
    b.querySelector('em').textContent = status
  })
}
let paths = []
function routes() {
  const svg = $('lines')
  svg.replaceChildren()
  const xy = (i) =>
    point(s.nodes[i]).map(
      (v, j) => v * 0.01 * (j ? svg.clientHeight : svg.clientWidth),
    )
  function draw(name, attributes) {
    const el = document.createElementNS('http://www.w3.org/2000/svg', name)
    for (const k in attributes) el.setAttribute(k, attributes[k])
    svg.append(el)
    return el
  }
  paths = s.lanes.map((l) => {
    const [x, y] = xy(l.a),
      [u, v] = xy(l.b),
      color = colors[l.kind]
    const d =
      'M' +
      x +
      ' ' +
      y +
      ' C' +
      (x + (u - x) * 0.38) +
      ' ' +
      y +
      ' ' +
      (u - (u - x) * 0.38) +
      ' ' +
      v +
      ' ' +
      u +
      ' ' +
      v
    draw('path', { d, fill: 'none', stroke: '#04131d', 'stroke-width': 12 })
    draw('path', {
      d,
      fill: 'none',
      stroke: color,
      'stroke-width': 7,
      opacity: 0.4,
    })
    const path = draw('path', {
      d,
      fill: 'none',
      stroke: color,
      'stroke-dasharray': '4 8',
      'stroke-width': 2,
    })
    const marks = l.slots.map(() =>
      draw('path', {
        d: [
          'M0 -8L6 0 0 8 -6 0Z',
          'M0 -8Q12 6 0 7Q-12 6 0 -8',
          'M0 -11L3 -3 10 0 3 3 0 11 -3 3 -10 0 -3 -3Z',
        ][l.kind],
        fill: color,
        stroke: '#ffeec6',
        style: 'filter:drop-shadow(0 0 5px ' + color + ')',
      }),
    )
    return { path, marks, len: path.getTotalLength(), lane: l }
  })
}
const still = matchMedia('(prefers-reduced-motion: reduce)').matches
function paint(f) {
  for (const { lane, path, marks, len } of paths) {
    const q = lane.slots
    path.style.strokeDashoffset = -(s.tick + f) * 12
    marks.forEach((m, i) => {
      m.style.display = q[i] ? '' : 'none'
      if (!q[i]) return
      const move = still || q[i + 1] || i === q.length - 1 ? 0 : f
      const p = path.getPointAtLength(
        len * (0.14 + (0.72 * (i + move)) / (q.length - 1)),
      )
      m.setAttribute('transform', 'translate(' + p.x + ' ' + p.y + ')')
    })
  }
}
function letter() {
  set(
    'heading',
    s.won ? 'I counted them twice.' : 'Leave the door on the latch.',
  )
  set(
    'story',
    s.won
      ? 'All seventeen. Your brother was last, of course. He’d gone back for a dog. When the bells struck together the snow lit up under their boots. He says there’s a light answering us across the lake. I think we ought to build a boat.'
      : 'The pass has gone white. Seventeen people are up there, and your brother has the only lamp. Our bell eats a little star each time it sings. I left the amber running. Bring dew to the foundry, then send the stars up to the tower. Three strokes mean we’re here. Five close together will show them the road.',
  )
  $('book').showModal()
}
$('letter').onclick = letter
$('audio').onclick = () => {
  ctx ??= new AudioContext()
  ctx.resume()
  sound = !sound
  set('audio', sound ? 'Sound on' : 'Sound off')
  tone(392, 1)
}
$('pause').onclick = () => {
  paused = !paused
  set('pause', paused ? 'Resume' : 'Pause')
}
$('fast').onclick = () => {
  speed = speed === 1 ? 2 : 1
  set('fast', speed + '×')
}
$('undo').onclick = () => {
  s = stack.pop()
  selected = null
  error = ''
  rebuild()
}
$('reset').onclick = () =>
  edit(() => {
    s = newValley()
    return true
  })
window.addEventListener('resize', routes)
let last = performance.now(),
  elapsed = 0
function frame(now) {
  if (running()) elapsed += Math.min(120, now - last) * speed
  last = now
  if (elapsed >= level.beat) {
    elapsed -= level.beat
    const before = s.total,
      won = s.won,
      tuning = s.tuning
    const events = step(s)
    if (!tuning && s.tuning) {
      selected = null
      error = ''
    }
    if (before < level.unlock && s.total >= level.unlock) {
      selected = null
      error = ''
      rebuild()
    }
    if (events.filter((i) => i === 2).length === 2) tone(261.6, 2.6)
    for (const i of events) {
      tone(i === 2 ? [392, 494, 587, 784][s.total % 4] : 196, i === 2 ? 2 : 0.3)
      if (!still)
        $('n' + i)
          .querySelector('i')
          .animate(
            [
              { filter: 'brightness(2) drop-shadow(0 0 18px #ffd073)' },
              { filter: 'brightness(1)' },
            ],
            500,
          )
    }
    labels()
    if (!won && s.won) letter()
  }
  paint(elapsed / level.beat)
  requestAnimationFrame(frame)
}
for (let i = 0; i < 17; i++) $('walk').append(document.createElement('i'))
level.cycle.forEach((_, i) => {
  const b = document.createElement('button')
  b.textContent = i + 1
  b.onclick = () =>
    edit(() => {
      s.gates[4] = i
      return true
    })
  $('beats').append(b)
})
rebuild()
requestAnimationFrame(frame)
