import assert from 'node:assert/strict';
import {execFile} from 'node:child_process';
import {join} from 'node:path';
import {promisify} from 'node:util';
import {openBrowser} from './chromium.mjs';
import {serve} from './static.mjs';

const [root] = process.argv.slice(2);
const {stdout} = await promisify(execFile)(join(root, 'snail-scheme'),
  ['build', '--target', 'browser', 'tests/programs/generators.scm'], {cwd: root});
const server = await serve(stdout.trim(), (path, response) => {
  if (path !== '') return false;
  response.writeHead(200, {'content-type': 'text/html'}).end('<!doctype html><title>Generators</title>');
  return true;
});
const browser = await openBrowser();
try {
  await browser.navigate('http://127.0.0.1:' + server.address().port + '/');
  const result = await browser.evaluate(`(async () => {
    const {createWasi, linkModule} = await import('./load.mjs');
    const {createRuntime, applicationEntry} = await import('./runtime.mjs');
    const {pageStreams, streamImports} = await import('./streams.mjs');
    const lines = [], errors = [], print = (fd, text) => (fd === 2 ? errors : lines).push(text);
    const runtime = createRuntime(), tasks = () => runtime.execution.tasks;
    const streams = streamImports(() => program, tasks, pageStreams(print));
    const program = await linkModule(async path => (await fetch(path)).arrayBuffer(), 'generators.wasm',
      createWasi({print}), {...runtime.imports, 'snail.core.streams': streams}, tasks);
    const {error} = await runtime.start(applicationEntry(program)).done;
    return {lines, errors, failure: error?.message ?? null};
  })()`);
  assert.deepEqual(result, {lines: ['another task ran during the pull', '12 3 22 4 end end'], errors: [], failure: null});
  console.log('Chromium interleaved two single-pass generators across a scheduler wait.');
} finally {
  await browser.close();
  server.close();
}
