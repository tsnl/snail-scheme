import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {createWasi, instantiate} from '../../host/browser/load.mjs';

const errors = [];
const wasi = createWasi({print(fd, line) { if (fd === 2) errors.push(line); }});
const module = await WebAssembly.compile(await readFile(process.argv[2]));
const imports = wasi.getImportObject();
let api, rejected = 0;
for (const entry of WebAssembly.Module.imports(module)) {
  if (entry.module.startsWith('snail.runtime.')) (imports[entry.module] ??= {})[entry.name] = () => {
    throw new Error('unused host service ' + entry.name);
  };
}
imports['snail.test'] = {reenter(token) {
  assert.throws(() => api['try-token'](token));
  assert.match(errors.at(-1), /resume crossed a control boundary/);
  rejected++;
}, 'interrupt-task'(owner) {
  assert.throws(() => api['outside-ticket']());
  assert.match(errors.at(-1), /no task is running/);
  assert.throws(() => api['tasks:turn'](owner, 0n));
  assert.match(errors.at(-1), /a scheduler turn is already running/);
  const inner = api['tasks:create']();
  api['break-inner'](inner);
  assert.throws(() => api['tasks:turn'](inner, 0n));
  assert.match(errors.at(-1), /interrupting task failed/);
  api['tasks:close'](inner);
}};
const instance = await instantiate(module, imports);
wasi.initialize(instance);
api = instance.exports;
assert.equal(api.outer(21n), 42n);
assert.equal(rejected, 1);
const item = api['make-box'](7n);
assert.equal(api['round-trip'](item), item);
const owner = api['tasks:create']();
api['park-outer'](owner);
assert.equal(api['tasks:turn'](owner, 0n), 0n);
assert.equal(api['tasks:turn'](owner, 0n), -1n);
api['tasks:close'](owner);
console.log('Reentrant host calls isolate resumptions and preserve managed object identity.');
