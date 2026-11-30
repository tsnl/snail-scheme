// A small imported PLY can cover far more tiles than it has Gaussians.
import assert from 'node:assert/strict';
import {execFile} from 'node:child_process';
import {join} from 'node:path';
import {promisify} from 'node:util';
import {openBrowser, until} from './chromium.mjs';
import {serve} from './static.mjs';

const [root] = process.argv.slice(2);
const {stdout} = await promisify(execFile)(join(root, 'snail-scheme'),
  ['build', '--release', '--target', 'browser', 'src/apps/splats/main.scm'], {cwd: root});

function sampleCloud() {
  const properties = [
    'x', 'y', 'z', 'f_dc_0', 'f_dc_1', 'f_dc_2', 'opacity',
    'scale_0', 'scale_1', 'scale_2', 'rot_0', 'rot_1', 'rot_2', 'rot_3',
  ];
  const count = 9;
  const header = Buffer.from(['ply', 'format binary_little_endian 1.0', 'element vertex ' + count,
    ...properties.map(name => 'property float ' + name), 'end_header', ''].join('\n'));
  const vertices = Buffer.alloc(count * properties.length * 4);
  const scale = Math.log(0.2);
  for (let i = 0; i < count; i++) {
    // Invisible rows spread out the starting camera's bounds around one red splat.
    const row = [(i - 4) / 4, 0, 0, 1.7, -1.7, -1.7, i === 4 ? 8 : -30,
      scale, scale, scale, 1, 0, 0, 0];
    row.forEach((value, j) => vertices.writeFloatLE(value, (i * row.length + j) * 4));
  }
  return Buffer.concat([header, vertices]);
}

const server = await serve(stdout.trim(), (path, response) => {
  if (path !== 'sample.ply') return false;
  response.writeHead(200, {'content-type': 'application/octet-stream'});
  response.end(sampleCloud());
  return true;
});
const browser = await openBrowser();
try {
  await browser.send('Emulation.setDeviceMetricsOverride', {
    width: 640, height: 480, deviceScaleFactor: 1, mobile: false,
  });
  await browser.navigate(`http://127.0.0.1:${server.address().port}/?cloud=/sample.ply`);
  await until(() => browser.evaluate('document.body.dataset.ready || document.body.dataset.error'),
    'the imported splat to render', 60);
  assert.equal(await browser.evaluate('document.body.dataset.error'), undefined);
  assert.equal(await browser.evaluate('document.querySelector("#status").textContent'), '9 gaussians');
  const {result: {data}} = await browser.send('Page.captureScreenshot', {format: 'png'});
  const redPixels = await browser.evaluate(`(async () => {
    const image = new Image();
    image.src = 'data:image/png;base64,${data}';
    await image.decode();
    const ctx = new OffscreenCanvas(image.width, image.height).getContext('2d');
    ctx.drawImage(image, 0, 0);
    const pixels = ctx.getImageData(240, 144, 160, 192).data;
    let red = 0;
    for (let i = 0; i < pixels.length; i += 4) {
      if (pixels[i] > 60 && pixels[i] > 2 * pixels[i + 1] && pixels[i] > 2 * pixels[i + 2]) red++;
    }
    return red;
  })()`);
  assert.ok(redPixels > 1000, `expected the splat across the center, saw ${redPixels} red pixels`);
  console.log('Splats grew its tile buffers and drew an imported PLY');
} finally {
  browser.close();
  server.close();
}
