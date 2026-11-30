// Build and run a shipped Node package per GPU workload. The compiler
// analyzes possible suspensions across a whole program. Combining graphics,
// tensors and splat training makes a single build much more expensive.
// wgpu uses the machine's GPU or the software driver lavapipe in CI.
//
//   node tests/gpu.mjs ROOT [DIRECTORY-OF-BUILT-PACKAGES]
import assert from 'node:assert/strict';
import {execFile} from 'node:child_process';
import {readFile} from 'node:fs/promises';
import {join} from 'node:path';
import {promisify} from 'node:util';
import {assertLines, deviceLines, halfLines, splatLines, tensorLines, trainingLines} from './gpu/expected.mjs';

const [root, packages] = process.argv.slice(2);
const execute = promisify(execFile);
async function buildPackage(name) {
  console.time(`Build ${name}`);
  const {stdout: directory} = await execute(join(root, 'snail-scheme'),
    ['build', '--target', 'node', `tests/gpu/${name}.scm`], {cwd: root});
  console.timeEnd(`Build ${name}`);
  return directory.trim();
}

async function packageDirectory(name) {
  const built = packages ? join(packages, name) : await buildPackage(name);
  const manifest = JSON.parse(await readFile(join(built, 'package.json'), 'utf8'));
  assert.ok(manifest.dependencies['@napi-rs/canvas'], `GPU dependencies in ${name}`);
  return built;
}

async function runPackage(built, args = [], env = {}) {
  const label = [...Object.entries(env).map(([k, v]) => `${k}='${v}'`), built, ...args].join(' ');
  console.time(label);
  const {stdout, stderr} = await execute(process.execPath, [join(built, 'main.mjs'), ...args],
    {cwd: root, env: {...process.env, ...env}});
  console.timeEnd(label);
  assert.deepEqual(stderr.split('\n').filter(line => line.startsWith('WebGPU')), [], `WebGPU errors in ${label}`);
  return stdout.trimEnd().split('\n');
}

async function checkPackage(name, expected, env = {}) {
  assertLines(await runPackage(await packageDirectory(name), [], env), expected);
}

// Shapes are part of each label. Check the length too, including empty
// readbacks, then compare every component within f32 tolerance.
async function checkTensorReference() {
  const built = await packageDirectory('node-tensor-reference');
  const expected = (await readFile(join(root, 'tests/gpu/tensor-reference.out'), 'utf8')).trimEnd().split('\n');
  for (const args of [[], ['fused'], ['gpu'], ['gpu', 'fused']]) {
    const lines = await runPackage(built, args);
    assert.equal(lines.length, expected.length);
    expected.forEach((row, i) => {
      const [label, ...want] = row.split(' ');
      const [name, ...got] = lines[i].split(' ');
      assert.equal(name, label);
      assert.equal(got.length, want.length, label);
      want.forEach((v, j) => assert.ok(Math.abs(Number(got[j]) - Number(v)) <= 1e-6 + 1e-5 * Math.abs(Number(v)),
        `${args.join(' ')} ${label} element ${j}: got ${got[j]}, expected ${v}`));
    });
  }
  await checkAxes(built);
}

// Tensor cores, where the device has cooperative matrices and f16: a
// 256 x 256 product on them agrees exactly with one in f32. A device
// without them says so, which passes.
async function checkMatrices() {
  const lines = await runPackage(await packageDirectory('node-matrices'), ['256']);
  const last = lines.at(-1);
  if (last.startsWith('this device lacks')) console.log(`node-matrices: ${last}`);
  else assert.equal(last, 'elements that differ: 0', 'cooperative and f32 products');
}

async function checkAxes(built) {
  const run = (op, axis) => execute(process.execPath, [join(built, 'main.mjs'), 'axis', op, String(axis)], {cwd: root});
  const fails = (op, axis, reason) => assert.rejects(run(op, axis), error => {
    assert.equal(error.stderr.trim(), `snail: tensor: ${reason}`, `${op}(${axis})`);
    return true;
  });
  for (const [count, ops] of [
    [2, ['sum', 'amax', 'amin', 'permute', 'squeeze', 'narrow', 'concat']],
    [3, ['stack', 'unsqueeze']],
    [0, ['scalar-sum']],
  ]) {
    const range = count ? `valid range ${-count} through ${count - 1}` : 'no axes';
    for (const op of ops) {
      for (const axis of [-count - 1, count]) {
        await fails(op, axis, `axis ${axis} out of bounds (${range})`);
      }
    }
  }
  await fails('permute', -1, 'repeated axis 1');
  assert.equal((await run('stack', -3)).stdout.trim(), '2,1,2');
  assert.equal((await run('unsqueeze', 2)).stdout.trim(), '1,2,1');
}

await checkPackage('node', ['format: rgba8unorm', ...deviceLines]);
await checkPackage('node-tensors', [...tensorLines, ...halfLines]);
// Again on the device opened without cooperative matrices, so a product
// of halves takes the path every device has.
await checkPackage('node-tensors', [...tensorLines, ...halfLines], {SNAIL_GPU_WITHOUT: 'wgpu-cooperative-matrix'});
// And on one without f16: every check in floats passes, and lowering
// halves refuses.
await assert.rejects(runPackage(await packageDirectory('node-tensors'), [], {SNAIL_GPU_WITHOUT: 'shader-f16'}),
  error => {
    assert.equal(error.stderr.trim().split('\n').at(-1),
      'snail: tensor lower: halves computes in f16, which this device lacks (shader-f16)');
    return true;
  });
await checkTensorReference();
await checkPackage('node-splat-training', [...splatLines, ...trainingLines]);
await checkMatrices();
