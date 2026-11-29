// Drive the same joystick controller with Chromium keyboard, pointer and gamepad input.
import assert from 'node:assert/strict';
import {execFile} from 'node:child_process';
import {writeFile} from 'node:fs/promises';
import {join, resolve} from 'node:path';
import {promisify} from 'node:util';
import {openBrowser, until} from './chromium.mjs';
import {serve} from './static.mjs';

const [directory, screenshot, shapedWebp] = process.argv.slice(2);
const root = resolve(directory);
const {stdout} = await promisify(execFile)(join(root, 'snail-scheme'),
  ['build', '--target', 'browser', 'src/apps/iygtw/main.scm'], {cwd: root});
const server = await serve(stdout.trim());
const browser = await openBrowser({hardware: process.env.SNAIL_WEBGPU_HARDWARE === '1'});
const read = () => browser.evaluate('Array.from(document.querySelectorAll(".meter dd"), el => el.textContent)');
const pos = async () => (await read())[1].split('/').map(parseFloat);
const speed = async () => parseFloat((await read())[0]);
const click = slot => browser.evaluate('document.querySelector(' + JSON.stringify(slot) + ').click()');
const key = (key, down) => browser.send('Input.dispatchKeyEvent', {type: down ? 'keyDown' : 'keyUp', key});
const mouse = (type, x, y, buttons) => browser.send('Input.dispatchMouseEvent',
  {type, x, y, buttons, button: type === 'mouseMoved' ? 'none' : 'left', clickCount: 1});
const restart = async () => {
  await click('.restart');
  await until(async () => Math.hypot(...await pos()) < 0.08, 'restart to return the pelvis to the origin');
};
try {
  await browser.send('Emulation.setDeviceMetricsOverride', {width: 960, height: 720, deviceScaleFactor: 0.8, mobile: false});
  await browser.send('Page.addScriptToEvaluateOnNewDocument', {source:
    'window.axes = [0,0]; Object.defineProperty(navigator,"getGamepads",{value:()=>[{connected:true,axes:window.axes}]});'});
  await browser.navigate('http://127.0.0.1:' + server.address().port);
  await until(async () => {
    const state = await browser.evaluate('({ready:document.body?.dataset.ready,error:document.body?.dataset.error})');
    if (state?.error) throw Error(state.error);
    return state?.ready;
  }, 'walking study to load');
  await until(async () => await speed() > 0.6, 'demonstration to accelerate');
  const rendered = async (format = 'png') => {
    const url = await browser.evaluate(`(async () => {
      const source = document.querySelector('#host'), sample = document.createElement('canvas');
      sample.width = 100; sample.height = 60;
      const ctx = sample.getContext('2d');
      const frame = source.toDataURL('image/${format}');
      const image = new Image(); image.src = frame; await image.decode();
      ctx.drawImage(image, 0, 0, 100, 60);
      const pixels = ctx.getImageData(30, 4, 40, 48).data;
      let clay = 0;
      for (let i = 0; i < pixels.length; i += 4) {
        if (pixels[i] > pixels[i+2] + 18 && pixels[i] > pixels[i+1] + 7) clay++;
      }
      return clay > 15 && frame;
    })()`);
    return url && Buffer.from(url.split(',')[1], 'base64');
  };
  const first = await until(rendered, 'skinned walker on the WebGPU canvas', 60);
  if (screenshot) await writeFile(screenshot, first);

  await click('.demo');
  await restart();
  await key('a', true);
  await until(async () => { const [x,z] = await pos(); return x > 0.65 && z > 0.35; }, 'keyboard to move screen-left');
  await key('a', false);
  await until(async () => await speed() < 0.16, 'key release to stop');
  await browser.evaluate('document.querySelectorAll("select")[0].value="High Meadow"; document.querySelectorAll("select")[1].value="Jaunty"');
  await until(async () => Math.hypot(...await pos()) < 0.10, 'terrain and reference change to restart');

  const [x, y, half] = await browser.evaluate('(()=>{const r=document.querySelector(".pad").getBoundingClientRect();return [r.x+r.width/2,r.y+r.height/2,r.width/2]})()');
  await mouse('mousePressed', x, y, 1);
  await mouse('mouseMoved', x, y - half*0.85, 1);
  await until(async () => { const [x,z] = await pos(); return x < -0.35 && z > 0.5; }, 'virtual stick to move screen-up');
  await mouse('mouseReleased', x, y - half*0.85, 0);
  await until(async () => await speed() < 0.16, 'pointer release to stop');
  await restart();
  await browser.evaluate('window.axes = [0.55,0]');
  await until(async () => { const [x,z] = await pos(); return x < -0.3 && z < -0.2; }, 'analogue gamepad to move screen-right');
  const stick = () => browser.evaluate('parseFloat(document.querySelector(".knob").style.getPropertyValue("--sx"))');
  assert.ok(Math.abs((await stick()) - 0.50) < 0.01);
  await until(async () => Math.abs((await speed()) - 0.8) < 0.25, 'physical speed to settle at half stick');
  await browser.evaluate('window.axes = [0,0]');
  await until(async () => await speed() < 0.16, 'gamepad release to stop');
  await click('.push');
  await until(async () => (await read())[2] === 'Pushed', 'shoulder impulse to reach the simulation');
  await until(async () => (await read())[2] === 'Upright' && await speed() < 0.16, 'walker to recover at rest');

  await browser.evaluate('document.querySelectorAll("select")[2].value="Female"');
  await click('.body-editor summary');
  const ratios = () => browser.evaluate('Array.from(document.querySelectorAll(".body-field input"), s => s.valueAsNumber)');
  const breadth = () => browser.evaluate('Number(document.querySelector(".stage").style.getPropertyValue("--breadth"))');
  assert.deepEqual(await ratios(), [100, 100, 100, 100, 100]);
  await browser.evaluate('for (const [i, n] of [115, 89, 104, 93, 110].entries()) { const s = document.querySelectorAll(".body-field input")[i]; s.valueAsNumber = n; s.dispatchEvent(new Event("input", {bubbles:true})); }');
  await until(async () => (await browser.evaluate('document.querySelector(".body-field output").textContent')) === '115%', 'editable ratios to be announced');
  await click('.apply-body');
  await until(async () => (await breadth()) === 0.93, 'selected proportions to reach the walker');
  await key('w', true);
  await until(async () => await speed() > 0.50, 'the retargeted walker to accelerate');
  const shaped = await until(() => rendered('webp'), 'female body walking with edited proportions', 60);
  if (shapedWebp) await writeFile(shapedWebp, shaped);
  await key('w', false);
  await restart();
  assert.equal(await breadth(), 0.93);
  await click('.random-body');
  await until(async () => (await ratios())[0] !== 115, 'seeded shape randomization');
  const sampled = await ratios();
  assert.ok(sampled.every(v => v >= 85 && v <= 115) && new Set(sampled).size > 1);
  await click('.standard-body');
  await until(async () => (await ratios()).every(v => v === 100) && (await breadth()) === 1, 'standard rig to be restored');
  await browser.evaluate('window.axes = [0.33, -0.44]');
  await until(async () => {
    const [x,z] = await browser.evaluate('["--sx","--sz"].map(k=>parseFloat(document.querySelector(".knob").style.getPropertyValue(k)))');
    return Math.abs(x-0.30)<0.01 && Math.abs(z-0.40)<0.01;
  }, 'the diagonal gamepad command to preserve its half-strength radius and 3:4 direction');
} finally {
  browser.close();
  server.close();
}
