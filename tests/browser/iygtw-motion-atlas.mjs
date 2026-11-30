// Exercise the locally installed motion bank, including a measured force event.
import assert from 'node:assert/strict';
import {mkdir} from 'node:fs/promises';
import {openBrowser, until, sleep} from './chromium.mjs';

const [url = 'http://127.0.0.1:8796/', out = 'build/motion-browser'] = process.argv.slice(2);
await mkdir(out, {recursive: true});
const browser = await openBrowser();
const read = expr => browser.evaluate(expr);
const text = id => read('document.getElementById('+JSON.stringify(id)+')?.textContent');
const click = id => read('document.getElementById('+JSON.stringify(id)+').click()');
const set = (id,value,event) => read('(()=>{const n=document.getElementById('+JSON.stringify(id)+');n.value='+JSON.stringify(value)+';n.dispatchEvent(new Event('+JSON.stringify(event)+',{bubbles:true}));})()');
const wait = (expr,msg) => until(()=>read(expr),msg,60);
try {
  await browser.navigate(url);
  await wait('document.body.dataset.ready==="true" && document.querySelectorAll(".bone").length>0','real motion');
  await click('play');
  await wait('document.querySelector("#play").textContent==="Play"','pause');
  await set('timeline','2.1','input');
  await wait('document.querySelector("#frame").textContent.includes("Frame 63 ")','seek to jump pose');
  await browser.screenshot(out+'/desktop.png');
  const old = await text('frame');
  await click('step');
  await until(async () => (await text('frame'))!==old,'single step');
  assert.equal(await text('play'),'Play');
  const first = await text('count');
  await click('next');
  await until(async () => (await text('count'))!==first,'next result page');
  await set('source','impact','change');
  await wait('document.querySelector("#source-name").textContent.includes("DeCIMo")','filter to measured impacts');
  await click('event');
  await wait('document.querySelector("#frame").textContent.includes("Frame 363 ")','measured contact force peak');
  const impactFrame = await text('frame');
  const clipLink = await read('document.querySelector("#permalink").href');
  const before = await read('document.querySelector(".bone.left").getAttribute("style")');
  await set('camera','Side','change');
  await until(async ()=>(await read('document.querySelector(".bone.left").getAttribute("style")'))!==before,'camera change');
  await browser.screenshot(out+'/impact.png');
  await set('search','no-such-take-9385','input');
  await wait('document.querySelector("#title").textContent==="No matching motion" && !document.querySelector(".bone")','empty results clear the stage');
  await set('search','','input');
  await set('source','style','change');
  await wait('document.querySelector("#source-name").textContent.includes("100STYLE") && document.querySelector("#clock").textContent.includes(" / ") && Number(document.querySelector("#timeline").max)>8','long BVH loaded');
  await set('timeline','8.3','input');
  await wait('Number(document.querySelector("#timeline").value)>8 && document.querySelector("#clock").textContent.startsWith("8.3")','playback window crossing');
  await set('world','Follow root','change');
  await browser.navigate(clipLink);
  await wait('document.body.dataset.ready==="true" && document.querySelector("#source-name").textContent.includes("DeCIMo")','shareable clip URL');
  await set('source','amass_walk','change');
  await wait('document.querySelector("#source-name").textContent.includes("AMASS") && document.querySelector(".bone") && document.querySelector("#details").textContent.includes("research-only")','official walking references');
  const manifest = await read(`(async()=>{
    const res=await fetch(document.getElementById('download').href);
    const bytes=await res.arrayBuffer(), view=new DataView(bytes), utf8=new TextDecoder();
    if(utf8.decode(bytes.slice(0,4))!=='MOT1') throw new Error('invalid shared clip');
    return JSON.parse(utf8.decode(bytes.slice(8,8+view.getUint32(4,true))));
  })()`);
  assert.equal(manifest.source,'amass_walk');
  assert.equal(manifest.names.length,52);
  assert.ok(['train','validation','test'].includes(manifest.source_record.split));
  await browser.screenshot(out+'/amass.png');
  if (await read('Boolean(document.querySelector("#source option[value=motionbricks_wide]"))')) {
    await set('source','motionbricks_wide','change');
    await set('search','hairpin','input');
    await wait('document.querySelector("#source-name").textContent.includes("MotionBricks") && document.querySelector("#title").textContent.toLowerCase().includes("hairpin") && document.querySelectorAll(".target-path").length===24','actual and commanded trajectories');
    await set('timeline','2.3','input');
    await wait('document.querySelector("#clock").textContent.startsWith("2.3")','trajectory seek');
    await browser.screenshot(out+'/trajectory.png');
  }
  await browser.navigate(clipLink);
  await wait('document.querySelector("#source-name")?.textContent.includes("DeCIMo")','return to measured contact');
  await browser.send('Emulation.setDeviceMetricsOverride',{width:390,height:844,deviceScaleFactor:1,mobile:true});
  await click('event');
  await sleep(400);
  assert.equal(await read('document.documentElement.scrollWidth<=innerWidth'),true);
  await browser.screenshot(out+'/mobile.png');
  console.log('Passed clip selection, pagination, empty results, window seek, single stepping, cameras, measured event, share link, mobile width.', await text('overview'),impactFrame);
} finally { browser.close(); }
