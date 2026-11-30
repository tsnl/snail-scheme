// The actual Wasm boundary: opaque values and staged byte records.
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {dirname, resolve} from 'node:path';
import {createWasi, instantiate} from '../../host/browser/load.mjs';

let api, constructors, memory, number = 42;
const seen = [], errors = [];
const wasi = createWasi({print: (fd, line) => { if (fd === 2) errors.push(line); }});
const host = {'snail.test': {
  text(count) { seen.push(['text', count]); return 7; },
  bytes(marker, address) {
    const pointer = address >>> 0, buffer = memory.buffer;
    const length = new DataView(buffer).getUint32(pointer, true);
    seen.push(['bytes', marker, [...new Uint8Array(buffer, pointer + 4, length)]]);
    return length;
  },
  managed() {
    // Wasm helpers own construction. JavaScript only carries refs.
    const bytes = constructors['payload-buffer'](4);
    for (const [index, byte] of [0, 255, 128, 1].entries()) constructors['payload-put'](bytes, index, byte);
    const result = constructors['payload-finish'](number, bytes);
    constructors['payload-put'](bytes, 2, 0); // Finished Bytes must hold their own copy.
    return result;
  },
}};
const filename = resolve(process.argv[2]);
// The target installs Node's capabilities, which this test leaves unused.
const module = await WebAssembly.compile(await readFile(filename));
const instance = await instantiate(module, {...unused(module), ...wasi.getImportObject(), ...host});
wasi.initialize(instance);
api = constructors = instance.exports;
memory = api.memory;
assert.throws(() => api.echo(null), TypeError);
assert.throws(() => api.value(null), TypeError);
const checkpoint = api.create();
const state = api.state(checkpoint);
assert.equal(api.echo(state), state);
assert.equal(api.value(state), 42n);
assert.throws(() => api.echo(42), TypeError);
assert.throws(() => api.discard(null), TypeError);
api.discard(state);
assert.throws(() => api.fail());
assert.match(errors.join('\n'), /a deliberate boundary trap/);
assert.equal(api.value(api.state(checkpoint)), 42n, 'a trap preserves the opaque checkpoint');
assert.equal(api.binary(), 4);
assert.equal(api.empty(), 0);
assert.equal(api.updated(), 2);
assert.deepEqual(seen, [['text', 2], ['bytes', 7, [0, 255, 128, 1]], ['bytes', 0, []], ['bytes', 9, [1, 2]]]);
const result = api.managed();
assert.equal(api['result-number'](result), 42);
assert.equal(api['inspect-bytes'](api['result-bytes'](result)), 128);
assert.throws(() => api['result-number']({}), TypeError);
assert.throws(() => api['inspect-bytes'](new Uint8Array(4)), TypeError);
number = -1;
assert.equal(api['result-number'](api.managed()), -1);
assert.equal(api.value(api.inferred(checkpoint, 43n)), 43n, 'a concrete inferred export needs no signature');
assert.equal(api.later(41n), 42n, "an exposed library function is handed the target's capabilities");
console.log('host boundary: opaque values, typed managed results and staged bytes');

// The imports of the capabilities the target installs, each failing if it
// is called.
function unused(module) {
  const imports = {};
  for (const {module: from, name, kind} of WebAssembly.Module.imports(module)) {
    if (kind !== 'function' || !from.startsWith('snail.runtime.')) continue;
    (imports[from] ??= {})[name] = () => { throw new Error(`this test does not provide ${from} ${name}`); };
  }
  return imports;
}
