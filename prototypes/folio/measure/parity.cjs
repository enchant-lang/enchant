// Run from the checkout root. Only these fixed expressions reach ec_eval.
const fs = require('node:fs');
const assert = require('node:assert/strict');
const {execFileSync} = require('node:child_process');
const moduleBytes = fs.readFileSync('priv/assets/enchant-browser.wasm');
const env = {ec_now_ms:()=>0, ec_storage_get:()=>-1, ec_storage_put:()=>0,
             ec_ws_send_bin:()=>0, ec_dom_op:()=>0, ec_log:()=>0};
const vm = new WebAssembly.Instance(new WebAssembly.Module(moduleBytes), {env}).exports;
function evaluate(source) {
  const buf = Buffer.from(source), ptr = vm.ec_alloc(buf.length);
  try {
    new Uint8Array(vm.memory.buffer, ptr, buf.length).set(buf);
    const status = vm.ec_eval(ptr, buf.length);
    const result = Buffer.from(vm.memory.buffer, vm.ec_res_ptr(), vm.ec_res_len()).toString();
    assert.equal(status, 0, result);
    return result;
  } finally { vm.ec_free(ptr, buf.length); }
}
evaluate(fs.readFileSync('priv/std/ec/code/selection.ec', 'utf8'));
const tree = '[[0 5 0 [1]] [0 5 0 [2 3]] [1 2 1 []] [3 4 1 []]]';
const cases = [
  ['map-span [[1 2 "😀😀"]] [1 3]', '[1 4]'],
  ['map-span [[1 1 "旅"]] [1 1]', '[1 2]'],
  ['map-span [[0 2 ""] [3 4 "ab"]] [2 5]', '[0 4]'],
  ['map-pos [[1 1 "a"]] 1', '1'],
  [`step ${tree} 1 2`, '[1 0 5]'],
  [`step ${tree} 1 1`, '[2 1 2]'],
  [`step ${tree} 2 0`, '[2 1 2]'],
  [`step ${tree} 2 3`, '[3 3 4]'],
  [`step ${tree} 3 2`, '[1 0 5]']
];
const calls = cases.map(([args]) => '(ec.dev.source.selection/' + args + ')');
const expected = cases.map(([,result]) => result);
assert.deepEqual(calls.map(evaluate), expected);
const source = "(require 'ec.dev.source.selection) [" + calls.join(' ') + ']';
const native = execFileSync('./bin/ec', ['eval', source], {encoding:'utf8'}).trim();
assert.equal(native, '[' + expected.join(' ') + ']');
console.log('Native and WASM passed', cases.length, 'selection cases');
