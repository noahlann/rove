#!/usr/bin/env node
import { execFileSync, spawn } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { existsSync, mkdirSync, readFileSync } from 'node:fs';
import { resolve, dirname } from 'node:path';
import { homedir, hostname } from 'node:os';
import { parseEnv } from 'node:util';
import { fileURLToPath } from 'node:url';
import { setTimeout as sleep } from 'node:timers/promises';
import { once } from 'node:events';
import { createInterface } from 'node:readline';
import { createServer } from 'node:net';
import {dataDir, pairingOrigin, serveDesktop, settings, sharedReady, showQR} from './desktop-service.mjs';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const { bundleName } = JSON.parse(readFileSync(resolve(root,'apps/mobile/ohos/AppScope/app.json5'),'utf8')).app;
if (!/^[a-zA-Z]\w*(?:\.[a-zA-Z]\w*){2}$/.test(bundleName)) throw new Error('Expected a three-part Rove bundle name');
const target = process.env.ROVE_EMULATOR || '127.0.0.1:5555';
const desktop=process.argv.includes('--desktop');
const emulator=!desktop || process.argv.includes('--emulator');
const service = desktop && !emulator && process.argv.includes('--service') ? settings() : null;
const release = service && JSON.parse(readFileSync(resolve(root,'release.json'),'utf8')).tag;
const configPath = resolve(root, '.rove/desktop.env');
const localConfig = desktop && !service && existsSync(configPath)
  ? parseEnv(readFileSync(configPath, 'utf8')) : {};
const origin = process.env.ROVE_PUBLIC_ORIGIN ?? localConfig.ROVE_PUBLIC_ORIGIN;
const publicOrigin = service ? service.origin : desktop && pairingOrigin(origin);
const port = desktop ? 19527 : Number(process.env.ROVE_EMULATOR_PORT || 24867);
if (!/^127\.0\.0\.1:\d+$/.test(target) || !Number.isInteger(port) || port < 1024 || port > 65535)
  throw new Error('Expected a local emulator and a valid TCP port');
const sdk = process.env.DEVECO_ROOT || '/mnt/c/Program Files/Huawei/DevEco Studio';
function hdc(...args) {
  return execFileSync(resolve(sdk,'sdk/default/openharmony/toolchains/hdc.exe'),['-t',target,...args],
    {cwd:'/mnt/c',encoding:'utf8',timeout:10000}).trim();
}
const address = '127.0.0.1:' + port;
const base = 'http://' + address;
const devicePort=desktop?24867:port;
const rule = 'tcp:' + devicePort;
const destination = 'tcp:' + port;
const data = service ? dataDir : resolve(process.env.ROVE_EMULATOR_DATA || resolve(root,'.rove/emulator'));
const packaged = resolve(root, 'rove-daemon');
const binary = service ? packaged : resolve(process.env.ROVE_DAEMON || (existsSync(packaged) ? packaged : resolve(root,'target/debug/rove-daemon')));
if (!existsSync(binary)) throw new Error('Run cargo build --locked -p rove-daemon first');
if (emulator && !hdc('list','targets','-v').split('\n').some(s=>s.startsWith(target+'\t') && s.includes('Connected')))
  throw new Error('Start RovePhone in DevEco Device Manager first');
if (emulator && hdc('fport','ls').includes(rule+' ')) throw new Error('Port forwarding already in use');
process.umask(0o077);
if (service && !sharedReady(service)) {
  console.log('Waiting for shared Codex at '+service.control);
  const waiting = await serveDesktop(null,null,null,release);
  while (!sharedReady(service)) await sleep(5000);
  await new Promise(done=>waiting.close(done));
}
// Never probe an existing listener with the new admin credential.
const probe = createServer();
probe.listen(port, '127.0.0.1');
await once(probe, 'listening');
probe.close();
await once(probe, 'close');
mkdirSync(data,{recursive:true});
const token = randomBytes(32).toString('hex');
// Emulator launches must not inherit desktop production delivery.
const pushFile = resolve(homedir(), '.config/rove/push.env');
const pushSettings = existsSync(pushFile) ? parseEnv(readFileSync(pushFile, 'utf8')) : {};
const account = process.env.ROVE_HUAWEI_SERVICE_ACCOUNT ?? pushSettings.ROVE_HUAWEI_SERVICE_ACCOUNT;
const pushMode = emulator ? 'test' : (process.env.ROVE_PUSH_MODE ?? pushSettings.ROVE_PUSH_MODE ?? 'test');
const env = { ...process.env, ROVE_PUSH_MODE:pushMode };
env.ROVE_MACHINE_NAME ??= localConfig.ROVE_MACHINE_NAME || hostname();
if(desktop) env.ROVE_WINDOWS_NOTIFY ??= '1';
if(desktop) env.ROVE_CODEX_AUDIO ??= localConfig.ROVE_CODEX_AUDIO ?? '0';
if (service) Object.assign(env, {
  CODEX_HOME:service.codexHome, ROVE_CODEX_MODE:service.mode,
  ROVE_MACHINE_NAME:service.name || hostname(), ROVE_CODEX_AUDIO:service.audio,
  ROVE_WINDOWS_NOTIFY:process.env.WSL_DISTRO_NAME ? '1' : '0'
});
if (account && !process.argv.includes('--no-push')) {
  if (!['test','production'].includes(pushMode)) throw new Error('Use test or production for ROVE_PUSH_MODE');
  env.ROVE_HUAWEI_SERVICE_ACCOUNT = account;
  env.ROVE_PUSH_CATEGORY ??= pushSettings.ROVE_PUSH_CATEGORY ?? 'WORK';
} else delete env.ROVE_HUAWEI_SERVICE_ACCOUNT;
const child = spawn(binary,['--codex'],{cwd:root,stdio:['ignore','inherit','inherit'],env:{
  ...env, ROVE_TOKEN:token,ROVE_LISTEN:address,ROVE_DATABASE:resolve(data,'rove.db'),
  ROVE_WORKSPACE_ROOT:service ? service.workspace : resolve(process.env.ROVE_WORKSPACE_ROOT || root)
}});
const exited = once(child,'exit');
let forwarded = false;
let consoleInput;
let desktopControl;
let qrExpiry;
let qrGeneration = 0;
function hideCode() {
  qrGeneration++;
  if (qrExpiry) console.clear();
  clearTimeout(qrExpiry);
  qrExpiry = undefined;
}
const stop = () => { if(child.exitCode===null && !child.signalCode) child.kill('SIGTERM'); };
process.once('SIGINT',stop);
process.once('SIGTERM',stop);
try {
  let identity;
  const headers = {Authorization:'Bearer '+token,'Content-Type':'application/json'};
  for(let i=0;i<80 && child.exitCode===null && !child.signalCode;i++){
    await sleep(200);
    if(child.exitCode!==null || child.signalCode) break;
    const r=await fetch(base+'/v1/identity',{headers,redirect:'error',signal:AbortSignal.timeout(1000)}).catch(()=>null);
    if(r?.ok){identity=await r.json();break;}
    if(r)throw new Error('Another server is listening on '+address);
  }
  if(!identity?.admin) {
    if(child.exitCode!==null || child.signalCode)
      throw new Error(`rove-daemon exited before startup (${child.signalCode ?? child.exitCode}). See the daemon error above.`);
    throw new Error('Timed out waiting for rove-daemon on '+address);
  }
  if(env.ROVE_HUAWEI_SERVICE_ACCOUNT) {
    const r=await fetch(base+'/v1/push/device',{headers,redirect:'error',signal:AbortSignal.timeout(3000)});
    const push=r.ok && await r.json();
    if(!push.configured || push.test!==(pushMode==='test')) throw new Error('Push Kit mode mismatch: expected '+pushMode);
    console.log('Push Kit: '+pushMode+' | requested category: '+(push.requested_category ?? 'unknown (update daemon)')+' | entitlement and delivery not verified');
  }
  if(desktop){
    if (service) desktopControl = await serveDesktop(base, headers, publicOrigin, release);
    const voice=await fetch(base+'/v1/voice',{headers,redirect:'error',signal:AbortSignal.timeout(3000)});
    if(voice.ok){
      const info=await voice.json();
      console.log('Codex audio: '+(info.codex_audio_opt_in?'experimental (model support not verified)':'off'));
    }
    console.log('Rove '+base+' | '+(publicOrigin ?? 'No phone pairing origin configured')+' | Ctrl+C to stop');
    if(process.env.WSL_DISTRO_NAME){
      let ready=false;
      for(let attempt=0;attempt<8 && !ready;attempt++){
        try {
          const response=execFileSync('curl.exe',['--noproxy','*','-fsS','--max-time','1',base+'/health'],{cwd:'/mnt/c',timeout:1600,stdio:['ignore','pipe','ignore']});
          ready=JSON.parse(response).service==='rove';
        }catch{}
        if(!ready)await sleep(350);
      }
      console.log(ready?'Windows localhost: ready':'Windows localhost unavailable. Check WSL forwarding.');
    }
    if(!service && process.stdin.isTTY && process.stdout.isTTY){
      console.log('Enter qr for read-only pairing, control for interactive pairing, clear to hide, or quit.');
      console.log('Enter workspace /absolute/path to register a project directory on this computer.');
      console.log('Enter sound to check notification sound, sound on or sound off to change it for all devices.');
      console.log('Enter push for recent Huawei test request IDs (not delivery receipts).');
      let pushPending=false;
      let soundPending=false;
      consoleInput=createInterface({input:process.stdin,output:process.stdout});
      consoleInput.on('SIGINT',stop);
      consoleInput.on('line',async value=>{
        if(value==='quit')return stop();
        if(value==='clear')return hideCode();
        if(value==='push'){
          if(pushPending)return;
          pushPending=true;
          try {
            const r=await fetch(base+'/v1/push/test-requests',{headers,redirect:'error',signal:AbortSignal.timeout(3000)});
            if(!r.ok)throw Error('HTTP '+r.status);
            const {items}=await r.json();
            if(!items.length)console.log('No Huawei test request IDs recorded in the last 72 hours.');
            for(const item of items.slice(0,12)){
              console.log(new Date(item.at_ms).toLocaleString()+' | device '+item.device+' | '+item.code+' | requestId '+item.request_id);
            }
          } catch(error){console.error('Push diagnostics unavailable: '+error.message);}
          finally {pushPending=false;}
          return;
        }
        if(['sound','sound on','sound off'].includes(value)){
          if(soundPending)return console.error('A notification sound request is already in progress.');
          soundPending=true;
          try {
            const change=value!=='sound';
            const r=await fetch(base+'/v1/settings',{
              headers,method:change?'POST':'GET',redirect:'error',signal:AbortSignal.timeout(3000),
              body:change?JSON.stringify({notify_sound:value==='sound on'}):undefined
            });
            const enabled=r.ok ? (await r.json()).notifications?.notify_sound : undefined;
            if(typeof enabled!=='boolean')throw Error('Check the daemon version.');
            console.log('Notification sound: '+(enabled?'on':'off')+' (subject to device settings)');
          } catch(error){console.error('Notification sound unavailable: '+error.message);}
          finally {soundPending=false;}
          return;
        }
        if(value.startsWith('workspace ')){
          const path=value.slice(10).trim();
          if(!path.startsWith('/'))return console.error('Use an absolute WSL path.');
          try {
            const r=await fetch(base+'/v1/workspaces',{headers,method:'POST',body:JSON.stringify({name:'',path}),redirect:'error',signal:AbortSignal.timeout(5000)});
            if(!r.ok)throw Error((await r.json()).message || 'Workspace registration failed');
            console.log('Workspace registered. Refresh workspaces in Rove.');
          } catch(error){console.error(error.message);}
          return;
        }
        if(!['qr','control'].includes(value))return;
        if (!publicOrigin) return console.error('Set ROVE_PUBLIC_ORIGIN in .rove/desktop.env and restart to enable QR pairing.');
        const generation=++qrGeneration;
        try{
          const body={scope:value==='qr'?'read':'control',endpoint:publicOrigin};
          const r=await fetch(base+'/v1/pairing/tickets',{headers,method:'POST',body:JSON.stringify(body),redirect:'error',signal:AbortSignal.timeout(3000)});
          if(!r.ok)throw Error('pairing unavailable');
          const {qr_rows:rows,expires_at_ms:expiry}=await r.json();
          if (generation!==qrGeneration || !Number.isFinite(expiry) || expiry<=Date.now()) return;
          clearTimeout(qrExpiry);
          qrExpiry=setTimeout(hideCode,expiry-Date.now());
          console.clear();
          console.log(publicOrigin+' | '+body.scope+' | single use, 5 min');
          showQR(rows);
        }catch{console.error('Pairing unavailable. Check service status or wait for previous codes to expire.');}
      });
    }
  }
  if(emulator){
  const result=hdc('rport',rule,destination);
  if(!result.includes('result:OK'))throw new Error(result);
  forwarded=true;
  const launch=['shell','aa','start','-a','EntryAbility','-b',bundleName];
  if(process.argv.includes('--pair')){
    const r=await fetch(base+'/v1/pairing/tickets',{method:'POST',headers,body:JSON.stringify({scope:'control',endpoint:'http://127.0.0.1:'+devicePort}),redirect:'error'});
    if(!r.ok) throw new Error('Pairing ticket unavailable');
    const {invitation}=await r.json();
    if(!invitation) throw new Error('Rebuild rove-daemon to enable quick pairing');
    launch.push('--ps','rove_emulator_pair',Buffer.from(invitation).toString('base64url'));
  }
  // HDC command errors can include the short-lived invitation.
  let opened;
  try { opened=hdc(...launch); } catch { throw new Error('Could not launch RovePhone'); }
  if(!opened.includes('successfully'))throw new Error('RovePhone launch failed');
  console.log('RovePhone: http://127.0.0.1:'+devicePort+'  |  Ctrl+C to stop');
  }
  console.log('ROVE_HOOK_SOCKET='+resolve(data,'hook.sock'));
  if(!desktop && process.stdout.isTTY && !process.argv.includes('--pair')){
    const r=await fetch(base+'/v1/pairing/tickets',{method:'POST',headers,body:JSON.stringify({scope:'control'}),redirect:'error'});
    if(!r.ok) throw new Error('Pairing ticket unavailable');
    console.log('One-time control ticket (5 min): '+(await r.json()).ticket);
  }
  const [code, signal] = await exited;
  if (code !== 0 && signal !== 'SIGTERM') process.exitCode = code || 1;
} catch (error) {
  console.error('Rove: '+error.message);
  process.exitCode = child.exitCode || 1;
} finally {
  desktopControl?.close();
  hideCode();
  consoleInput?.close();
  stop();
  const timer=setTimeout(()=>child.kill('SIGKILL'),8000);
  try { await exited; } finally {
    clearTimeout(timer);
    if(forwarded)hdc('fport','rm',rule,destination);
  }
}
