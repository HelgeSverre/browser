// Run from the repository root under agent/with-benchmark-lock. Only address child PIDs.
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { spawn, execFile, execFileSync } from 'node:child_process';
import { once } from 'node:events';
import { readFileSync, mkdtempSync, copyFileSync, rmSync } from 'node:fs';
import { createServer } from 'node:http';
import { homedir } from 'node:os';
import { resolve } from 'node:path';
import { createInterface } from 'node:readline';
import { promisify } from 'node:util';
import { setTimeout as sleep } from 'node:timers/promises';

const tag = randomUUID();
const piano = process.env.MIDI_PROBE || homedir()+'/code/virtual-piano/Virtual Piano.app/Contents/MacOS/VirtualPiano';
const page = readFileSync(new URL('page.html',import.meta.url));
const folder = mkdtempSync(resolve('agent/output/midi-qa-'));
const app = folder+'/ShellUnderTest';
const steps = new Map(), events = [];
let browser, probe, failure;
const server = createServer(async (req,res)=>{
  const key = req.url.split('?')[0].slice(1);
  if (req.method === 'GET') {
    res.writeHead(200, {'Content-Type':'text/html; charset=utf-8'});
    return res.end(page);
  }
  let data = '';
  for await (const chunk of req) data+=chunk;
  console.log(key,data);
  if (key==='error') failure = Error(data);
  steps.set(key,{value:data && JSON.parse(data),res});
  if (key!=='pending' && key!=='revoked') res.end('ok');
});
async function until(predicate, description) {
  const end = Date.now()+15000;
  while(!predicate()) {
    if(failure) throw failure;
    if(Date.now()>end) throw Error('Timed out waiting for '+description);
    await sleep(25);
  }
}
async function step(key) {
  await until(()=>steps.has(key),key);
  return steps.get(key).value;
}
async function command(line,event) {
  const offset=events.length;
  probe.stdin.write(line+'\n');
  await until(()=>events.slice(offset).some(x=>x.event===event),line);
}
function qa(...args) {
  return execFileSync('agent/output/qa/shellqa',args,{
    env:{...process.env,QA_PID:String(browser.pid)},encoding:'utf8',timeout:10000
  });
}
function launch(route) {
  browser=spawn(app,['--profile='+folder+'/'+route, 'http://127.0.0.1:'+server.address().port+'/'+route+'?'+tag],
    {stdio:['ignore','ignore','inherit']});
  browser.on('error',e=>failure=e);
}
async function stop(child) {
  if(!child?.pid || child.exitCode!==null || child.signalCode) return;
  const exited=once(child,'exit');
  child.kill();
  await exited;
}
async function prompt(sysex) {
  // Keep serving the page while the child waits for the prompt.
  await sleep(200);
  const controls=steps.has('revoked') ? qa('tree') : '';
  if(!controls.includes('#permission-prompt.allow') && controls.includes('#address-chip.0 label="MIDI')) {
    qa('press','address-chip.0');
  }
  await promisify(execFile)('agent/output/qa/shellqa',['wait','permission-prompt.allow','--seconds','10'],{
    env:{...process.env,QA_PID:String(browser.pid)},timeout:12000
  });
  const tree=qa('tree','permission-prompt');
  assert.equal(tree.includes('can reprogram'),sysex,tree);
}
async function allow(sysex) {
  await prompt(sysex);
  qa('press','permission-prompt.remember');
  qa('press','permission-prompt.allow');
  await sleep(350);
}
async function reset(id) {
  const row='permission-prompt.'+id;
  qa('wait',row);
  assert.match(qa('get',row),/value="Allow"/);
  qa('press',row);
  await sleep(180);
  qa('key','up','return');
  await sleep(180);
  assert.match(qa('get',row),/value="Ask"/);
}
try {
  copyFileSync('.build/debug/Browser',app);
  server.listen(0,'127.0.0.1');
  await once(server,'listening');
  probe=spawn(piano,['--probe',tag],{stdio:['pipe','pipe','inherit']});
  probe.on('error',e=>failure=e);
  createInterface({input:probe.stdout}).on('line',line=>{
    console.log(line);
    const data=JSON.parse(line);
    if(data.event==='error') failure=Error(line);
    events.push(data);
  });
  await until(()=>events.some(x=>x.event==='ready'),'virtual endpoints');
  launch('refuse');
  await prompt(false);
  qa('key','escape');
  assert.equal(await step('dismissed'),'prompt');
  await prompt(false);
  qa('press','permission-prompt.remember');
  qa('press','permission-prompt.deny');
  assert.equal(await step('denied'),'denied');
  await stop(browser);
  launch('exercise');
  await allow(false);
  await allow(true);
  await step('listening');
  await command('send 20b00740','sent');
  await sleep(80);
  await command('send 30137d01 02000000','sent');
  await command('send 30310300 00000000','sent');
  await sleep(80);
  await command('send 20c00300','sent');
  const {ordinary,exclusive}=await step('input');
  assert.deepEqual(ordinary.map(x=>x[0]),[[176,7,64],[192,3]]);
  assert.deepEqual(exclusive.map(x=>x[0]),[[176,7,64],[240,125,1,2,3,247],[192,3]]);
  const sent=events.filter(x=>x.event==='sent');
  const inputDelta=ordinary[1][1]-ordinary[0][1];
  const nativeDelta=(sent[3].ns-sent[0].ns)/1e6;
  console.log('Input intervals in ms',inputDelta,nativeDelta,'dispatch delays',exclusive.map(x=>x[2]-x[1]));
  assert.ok(Math.abs(inputDelta-nativeDelta)<30);
  const received=()=>events.filter(x=>x.event==='receive');
  // The first four sends are single-word program changes. CoreMIDI can
  // deliver several of them together, sharing one callback timestamp.
  const arrivals=received().flatMap(({words,ns})=>words.map(()=>ns));
  const output=arrivals.slice(0,4).map(ns=>(ns-arrivals[0])/1e6);
  console.log('Output offsets in ms',output);
  for (const [i,ms] of [0,150,300,300].entries()) assert.ok(Math.abs(output[i]-ms)<80);
  await step('unplug');
  await command('remove','removed');
  await step('plug');
  await command('connect','connected');
  const changes=await step('reopened');
  assert.deepEqual(changes,[['port','disconnected','pending'],['access','disconnected','pending'],
    ['port','connected','open'],['access','connected','open']]);
  await command('send 20c00900','sent');
  await step('revoke');
  qa('press','site-settings');
  await reset('midiSysex');
  await step('reset');
  await reset('midi');
  assert.deepEqual(await step('revoked'),['prompt','prompt']);
  if(qa('tree').includes('#permission-prompt.done')) qa('press','permission-prompt.done');
  steps.get('revoked').res.end('continue');
  await allow(false);
  await step('pending');
  await prompt(true);
  steps.get('pending').res.end('navigate');
  assert.equal(await step('left'),'prompt');
  qa('wait','permission-prompt','--gone');
  await sleep(3300);
  assert.deepEqual(received().flatMap(x=>x.words),[
    '20c00100','20c00200','20c00300','20c00400','30167d01','02030405','30310600','00000000',
    '20c00500','20c00600','20c00700']);
  await command('quit','closed');
  console.log('PASS');
} catch (error) {
  if (browser?.pid && browser.exitCode === null) console.error(qa('tree'));
  throw error;
} finally {
  await stop(browser);
  if(probe?.pid && !probe.stdin.destroyed) probe.stdin.end('quit\n');
  if(probe?.pid && probe.exitCode===null && !probe.signalCode) {
    await Promise.race([once(probe,'exit'),sleep(1000)]);
    await stop(probe);
  }
  server.closeAllConnections();
  server.close();
  rmSync(folder,{recursive:true,force:true});
}
