import { test } from 'node:test';
import assert from 'node:assert/strict';
import { projectionView } from '../../packages/datom/src/browser/projection-view.mjs';

function setup(t) {
  const page = new EventTarget();
  const win = new EventTarget();
  const output = {ownerDocument:page, textContent:'before'};
  let wall = 1000, elapsed = 0, next = 0;
  const pending = new Map();
  t.mock.method(Date, 'now', () => wall);
  page.defaultView = win;
  win.performance = {now: () => elapsed};
  win.setTimeout = (fn, ms) => {
    pending.set(++next, {fn, ms});
    return next;
  };
  win.clearTimeout = id => pending.delete(id);
  const view = projectionView(output, rows => String(rows[0][1]));
  const show = (position, until, value) => view.apply(position, {position, until, rows:[[1, value]]});
  function advance(time, delta = time) {
    elapsed += time;
    wall += delta;
  }
  function timer() {
    assert.equal(pending.size, 1);
    return pending.values().next().value;
  }
  assert.equal(output.textContent, '');
  return {view, show, advance, output, win, page, timer, pending};
}

test('a backward clock step and duplicate delivery cannot renew a position', t => {
  const {show, output, advance, timer, pending} = setup(t);
  show(1, 2000, 42);
  assert.equal(timer().ms, 1000);
  advance(600, -500);
  show(1, 5000, 90);
  assert.equal(output.textContent, '42');
  assert.equal(timer().ms, 400);
  advance(400);
  timer().fn();
  show(1, 5000, 90);
  assert.equal(output.textContent, '');
  assert.equal(pending.size, 0);
});

test('a late timer cannot remove a valid replacement, a delayed reply cannot undo withdrawal', t => {
  const {view, show, output, advance, timer, pending} = setup(t);
  show(1, 1100, 1);
  const late = timer().fn;
  advance(50);
  show(2, 1400, 2);
  advance(51);
  late();
  assert.equal(output.textContent, '2');
  assert.equal(timer().ms, 299);
  view.apply(3, {error:'unavailable'});
  show(2, 1400, 2);
  show(3, 1400, 3);
  assert.equal(output.textContent, '');
  assert.equal(pending.size, 0);
});

test('resume rechecks wall time and page exit retires the view', t => {
  const {show, output, advance, page, win, timer, pending} = setup(t);
  show(1, 1000, 1);
  assert.equal(output.textContent, '');
  show(2, 2 ** 40, 2);
  assert.equal(timer().ms, 2147483647);
  advance(0, 2 ** 40);
  page.dispatchEvent(new Event('visibilitychange'));
  assert.equal(output.textContent, '');
  show(3, 2 ** 41, 3);
  assert.equal(output.textContent, '3');
  win.dispatchEvent(new Event('pagehide'));
  show(4, 2 ** 41, 4);
  assert.equal(output.textContent, '');
  assert.equal(pending.size, 0);
});

test('withdrawal clears before storage and fences earlier in-flight replies', t => {
  const {view, show, output, pending} = setup(t);
  show(1, 5000, 1);
  const delayed = view.begin({kind:'snapshot', position:2, until:5000});
  const withdrawal = view.begin({kind:'clear', position:3, until:0});
  assert.equal(output.textContent, '');
  assert.equal(pending.size, 0);
  delayed({position:2, until:5000, rows:[[1,2]]});
  show(2, 5000, 2);
  assert.equal(output.textContent, '');
  show(4, 5000, 4);
  withdrawal({error:'storage'});
  assert.equal(output.textContent, '4');
});

test('worker latency consumes the original display budget even after a clock rollback', t => {
  const {view, show, output, advance, timer} = setup(t);
  show(1, 1100, 1);
  const finish = view.begin({kind:'delta', position:2, until:1200});
  advance(101, -200);
  timer().fn();
  assert.equal(output.textContent, '');
  advance(100, 0);
  finish({position:2, until:1200, rows:[[1,2]]});
  assert.equal(output.textContent, '');
  const next = view.begin({kind:'snapshot', position:3, until:2000});
  next({position:3, until:2100, rows:[[1,3]]});
  next({position:3, until:2000, rows:[[1,3]]});
  assert.equal(output.textContent, '');
});

test('only the newest pending callback can replace the display', t => {
  const {view, output, win} = setup(t);
  const start = position => view.begin({kind:'snapshot', position, until:5000});
  const one = start(1), two = start(2);
  two({position:2, until:5000, rows:[[1,2]]});
  one({error:'storage'});
  two({error:'storage'});
  assert.equal(output.textContent, '2');
  const three = start(3);
  win.dispatchEvent(new Event('pagehide'));
  three({position:3, until:5000, rows:[[1,3]]});
  assert.equal(output.textContent, '');
});

test('a stalled replacement cannot leave an older, longer lease on screen', t => {
  const {view, show, output, advance, timer} = setup(t);
  show(1, 5000, 1);
  view.begin({kind:'snapshot', position:2, until:1100});
  assert.equal(timer().ms, 100);
  advance(100);
  timer().fn();
  assert.equal(output.textContent, '');
});
