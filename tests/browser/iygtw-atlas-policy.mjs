// Exercise the real trained checkpoint and normalized MOT1 files in a running Atlas.
import assert from 'node:assert/strict';
import {mkdir} from 'node:fs/promises';
import {openBrowser, until, sleep} from './chromium.mjs';

const [url='http://127.0.0.1:8796/',out='build/atlas-policy-views']=process.argv.slice(2);
await mkdir(out,{recursive:true});
const browser=await openBrowser();
const evalPage=s=>browser.evaluate(s);
const element=id=>'document.getElementById('+JSON.stringify(id)+')';
const click=id=>evalPage(element(id)+'.click()');
const change=(id,value,event='change')=>evalPage('(()=>{const e='+element(id)+';e.value='+JSON.stringify(value)+';e.dispatchEvent(new Event('+JSON.stringify(event)+',{bubbles:true}));})()');
const wait=(s,label)=>until(()=>evalPage(s),label,120);
async function frame(t,name) {
  await change('timeline',String(t),'input');
  await wait(element('play')+'.textContent==="Play" && '+element('frame')+'.textContent.includes("Physics tick '+(Math.floor(t*30)+1)+' ")','seek '+name);
  await browser.screenshot(out+'/'+name+'.png');
}
try {
  await browser.navigate(url+'?clip=2e21e19de23e775f5cd9fdf1');
  await wait('document.body.dataset.ready==="true" && '+element('title')+'?.textContent.includes("s5/walking2")','native capture');
  await change('policy-reference','cycle');
  await click('policy-run');
  await wait('document.querySelectorAll(".bone.policy-body").length===10 && document.querySelectorAll(".bone.target-body").length===10','paired rollout');
  assert.match(await evalPage(element('policy-status')+'.textContent'),/7.73 s/);
  await frame(.2,'start');await frame(3.2,'middle');await frame(7.7,'fall');
  await click('play');
  await wait(element('play')+'.textContent==="Play" && '+element('frame')+'.textContent.includes("232")','fall holds');
  await click('policy-back');
  await wait('!document.querySelector(".policy-body") && '+element('title')+'.textContent.includes("s5/walking2")','return to source');
  await change('policy-mode','network');await click('policy-run');
  await wait('document.querySelector(".policy-body") && '+element('policy-status')+'.textContent.includes("source start")','finite source window');
  await click('policy-back');
  await change('source','style');
  await change('search','Neutral','input');
  await wait(element('title')+'.textContent.includes("Neutral") && '+element('cycle-option')+'.disabled','new reference');
  await change('timeline','1.2','input');
  await change('policy-origin','cursor');await click('policy-run');
  await wait('document.querySelector(".policy-body") && '+element('policy-status')+'.textContent.includes("source start")','second source from playhead');
  await browser.send('Emulation.setDeviceMetricsOverride',{width:390,height:844,deviceScaleFactor:1,mobile:true});
  await sleep(200);assert.equal(await evalPage('document.documentElement.scrollWidth<=innerWidth'),true);
  await browser.screenshot(out+'/mobile.png');
  console.log('Passed two reference sources, native MOT1 playback, matched fall, both controller modes, seeking, terminal stop and mobile layout.');
} finally {browser.close();}
