// Exercise the real trained checkpoint and normalized MOT1 files in a running Atlas.
import assert from 'node:assert/strict';
import {mkdir} from 'node:fs/promises';
import {openBrowser, until, sleep} from './chromium.mjs';

const [url='http://127.0.0.1:8796/',out='build/atlas-policy-views',expected='232']=process.argv.slice(2);
const expectedTicks=Number(expected);
await mkdir(out,{recursive:true});
const browser=await openBrowser();
const evalPage=s=>browser.evaluate(s);
const element=id=>'document.getElementById('+JSON.stringify(id)+')';
const click=id=>evalPage(element(id)+'.click()');
const change=(id,value,event='change')=>evalPage('(()=>{const e='+element(id)+';e.value='+JSON.stringify(value)+';e.dispatchEvent(new Event('+JSON.stringify(event)+',{bubbles:true}));})()');
const wait=async(s,label)=>{
  try {await until(()=>evalPage(s),label,120);}
  catch(error){throw new Error(error.message+'; '+await evalPage(element('policy-status')+'?.textContent'));}
};
async function frame(t,name) {
  await change('timeline',String(t),'input');
  await wait(element('play')+'.textContent==="Play" && '+element('frame')+'.textContent.includes("Physics tick '+(Math.floor(t*30)+1)+' ")','seek '+name);
  await browser.screenshot(out+'/'+name+'.png');
}
async function backToCapture() {
  await click('policy-back');
  await wait('!document.querySelector(".policy-body") && !'+element('policy-run')+'.disabled && '+element('policy-status')+'.textContent.startsWith("Run up to")','source ready');
}
try {
  await browser.navigate(url+'?clip=2e21e19de23e775f5cd9fdf1');
  await wait('document.body.dataset.ready==="true" && '+element('title')+'?.textContent.includes("s5/walking2")','native capture');
  await change('policy-reference','cycle');
  await click('policy-run');
  await wait('document.querySelectorAll(".bone.policy-body").length===10 && document.querySelectorAll(".bone.target-body").length===10','paired rollout');
  assert.ok((await evalPage(element('policy-status')+'.textContent')).includes((expectedTicks/30).toFixed(2)+' s'));
  await frame(.2,'start');await frame(Math.min(3.2,expectedTicks/60),'middle');await frame((expectedTicks-.5)/30,'terminal');
  await click('play');
  await wait(element('play')+'.textContent==="Play" && '+element('frame')+'.textContent.includes("Physics tick '+expectedTicks+' ")','terminal holds');
  await backToCapture();
  for(const [mode,label,name] of [['refined','one planner update','one-update'],['refine2','two planner updates','two-updates']]) {
    await change('policy-mode',mode);await click('policy-run');
    await wait('document.querySelector(".policy-body") && '+element('policy-status')+'.textContent.includes('+JSON.stringify(label)+')',label);
    await browser.screenshot(out+'/'+name+'.png');
    await backToCapture();
  }
  await change('policy-mode','network');await click('policy-run');
  await wait('document.querySelector(".policy-body") && '+element('policy-status')+'.textContent.includes("source start")','finite source window');
  await backToCapture();
  await browser.navigate(url+'?clip=66c6c2ad6869e24a3c7605f9');
  await wait(element('title')+'.textContent.includes("Neutral") && '+element('cycle-option')+'.disabled','new reference');
  await change('policy-mode','network');
  await change('timeline','1.2','input');
  await change('policy-origin','cursor');await click('policy-run');
  await wait('document.querySelector(".policy-body") && '+element('policy-status')+'.textContent.includes("source start")','second source from playhead');
  await browser.send('Emulation.setDeviceMetricsOverride',{width:390,height:844,deviceScaleFactor:1,mobile:true});
  await sleep(200);assert.equal(await evalPage('document.documentElement.scrollWidth<=innerWidth'),true);
  await browser.screenshot(out+'/mobile.png');
  console.log('Passed two reference sources, native MOT1 playback, matched fall, all four controller modes, seeking, terminal stop and mobile layout.');
} finally {browser.close();}
