import assert from 'node:assert/strict';
import {execFile,execFileSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {copyFileSync,existsSync,mkdirSync,mkdtempSync,readFileSync,rmSync,symlinkSync,writeFileSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {dirname,join,resolve} from 'node:path';
import {promisify} from 'node:util';
import {newer,readRelease,version} from './rove-update.mjs';

const base = 'https://github.com/noahlann/rove/releases';
const tag = 'v1.10.0+install.2';
const name = 'rove-1.10.0-linux-'+process.arch;
const filename = name+'.tar.gz';
const root = resolve(import.meta.dirname,'..');

// Only the child CLI imports this test as a preload. Never contact GitHub in tests.
if (process.env.ROVE_TEST_GITHUB) {
  const home = process.env.HOME;
  globalThis.fetch = async (url,options)=>{
    assert.equal(options.redirect,'manual');
    const target = String(url);
    const download = base+'/download/'+encodeURIComponent(tag)+'/';
    const redirect = location=>new Response(null,{status:302,headers:{location}});
    if (target===base+'/latest') return redirect(base+'/tag/'+tag);
    assert.notEqual(process.env.ROVE_TEST_GITHUB,'check','unexpected download');
    if (target===download+'SHA256SUMS') return new Response(readFileSync(join(home,'SHA256SUMS')));
    if (target===download+filename) return redirect('https://release-assets.githubusercontent.com/test');
    assert.equal(target,'https://release-assets.githubusercontent.com/test');
    return new Response(readFileSync(join(home,filename)));
  };
} else {
  const home = mkdtempSync(join(tmpdir(),'rove updates '));
  try { await test(home); }
  finally { rmSync(home,{recursive:true,force:true}); }
}

async function test(home) {
  assert.ok(newer({tag:'v1.9.9'},'v1.10.0'));
  assert.ok(newer({tag:'v1.10.0+install.1'},tag));
  assert.ok(!newer({tag},tag));
  assert.ok(!newer({tag},'v1.10.0'));
  assert.ok(!newer({tag:'v1.10.0',source:true},tag));
  for (const bad of ['v2.0.0-beta','v2.0.0/../','v2.0.0+anything','v01.0.0'])
    assert.throws(()=>version(bad));

  const app = join(home,'.local/lib/rove');
  const cli = join(home,'.local/bin/rove');
  const units = join(home,'.config/systemd/user');
  const timer = join(units,'rove-update.timer');
  const updater = join(units,'rove-update.service');
  const data = join(home,'.local/share/rove/desktop/rove.db');
  const config = join(home,'.config/rove/desktop.env');
  const runtime = join(home,'rove-desktop');
  const env = {HOME:home,XDG_RUNTIME_DIR:home,PATH:[home,dirname(process.execPath),'/usr/bin','/bin'].join(':'),
    NODE_OPTIONS:'--import='+import.meta.url,ROVE_TEST_GITHUB:'check',STATE:'active'};
  const run = async (...args)=>(await promisify(execFile)(existsSync(cli)?cli:join(home,name,'rove'),args,{env,timeout:15000})).stdout;
  const actions = ()=>readFileSync(join(home,'actions'),'utf8');
  writeFileSync(join(home,'systemctl'),`#!/bin/sh
echo "$@" >> "$HOME/actions"
case "$*" in
  *UnitFileState*) echo UnitFileState=enabled; echo ActiveState=active;;
  *ActiveState*) echo "$STATE";;
esac
`,{mode:0o700});
  mkdirSync(runtime,{mode:0o700});
  const source = join(home,name);
  const metadata = join(source,'release.json');
  const current = {tag:'v1.9.9',schema:10,arch:process.arch};
  for (const file of ['rove','scripts/rove-desktop','scripts/rove-service.mjs','scripts/rove-update.mjs',
    'scripts/desktop-service.mjs','scripts/rove-hook.mjs','scripts/rove-hooks.mjs','scripts/run-emulator.mjs',
    'apps/mobile/ohos/AppScope/app.json5']) {
    mkdirSync(dirname(join(source,file)),{recursive:true});
    copyFileSync(join(root,file),join(source,file));
  }
  writeFileSync(join(source,'rove-daemon'),'#!/bin/sh\nexit 0\n',{mode:0o700});
  writeFileSync(metadata,JSON.stringify(current));
  await run('install','--name','Original PC');
  await assert.rejects(promisify(execFile)('flock',['-n',app+'.lock',cli,'update'],{env}),/operation is in progress/);
  const original = readFileSync(config,'utf8');
  writeFileSync(data,'private database');
  assert.ok(!existsSync(timer));
  assert.match(await run('auto-update','status'),/off/);
  writeFileSync(timer,'# custom timer');
  await assert.rejects(run('auto-update','on'),/Custom update unit/);
  assert.equal(readFileSync(timer,'utf8'),'# custom timer');
  rmSync(timer);
  await run('auto-update','on');
  assert.match(await run('auto-update','status'),/on/);
  assert.match(readFileSync(timer,'utf8'),/OnCalendar=daily/);
  assert.match(readFileSync(updater,'utf8'),/update --scheduled/);
  await run('auto-update','off');
  assert.ok(!existsSync(timer) && !existsSync(updater));
  await assert.rejects(run('update','--scheduled'),/disabled/);
  await run('auto-update','on');
  assert.match(await run('update','--check'),/Update available/);
  assert.equal(readRelease(app).tag,current.tag);

  process.env.XDG_RUNTIME_DIR=home;
  const {desktopRequest,serveDesktop} = await import('./desktop-service.mjs');
  const waiting = await serveDesktop(null,null,null,current.tag);
  try {
    assert.deepEqual(await desktopRequest(),{release:current.tag,waiting:true});
    await assert.rejects(desktopRequest('control'),/Waiting for shared Codex/);
  } finally { await new Promise(done=>waiting.close(done)); }
  const desktop = await serveDesktop('http://127.0.0.1',{},null,current.tag);
  const fetch = globalThis.fetch;
  try {
    const task = {status:'idle',pending_count:0};
    globalThis.fetch = async ()=>Response.json({mode:'shared_codex',connected:true,capabilities:{},tasks:[task]});
    assert.equal((await desktopRequest()).busy,false);
    task.pending_count=1;
    assert.match(await run('update','--scheduled'),/deferred/);
    task.pending_count=0;
    task.status='running';
    assert.equal((await desktopRequest()).busy,true);
    task.status='idle';
    writeFileSync(config,original.replace('"shared"','"managed"'));
    assert.match(await run('update','--scheduled'),/Managed or auto/);
    writeFileSync(config,original);
  } finally {
    globalThis.fetch=fetch;
    await new Promise(done=>desktop.close(done));
  }

  const archive = (schema=10)=>{
    writeFileSync(metadata,JSON.stringify({...current,tag,schema}));
    execFileSync('tar',['-czf',filename,name],{cwd:home});
    const digest = createHash('sha256').update(readFileSync(join(home,filename))).digest('hex');
    writeFileSync(join(home,'SHA256SUMS'),digest+'  '+filename+'\n');
  };
  const {createServer} = await import('node:http');
  const {once} = await import('node:events');
  let busyAfter = Infinity;
  let waitingForCodex = 'never';
  const server = createServer((req,res)=>{
    assert.equal(req.url,'/status');
    const release = readRelease(app).tag;
    if (waitingForCodex==='always' || (waitingForCodex==='after' && release===tag))
      return res.end(JSON.stringify({release,waiting:true}));
    res.end(JSON.stringify({mode:'shared_codex',connected:true,release,busy:--busyAfter<0}));
  });
  server.listen(join(runtime,'control.sock'));
  await once(server,'listening');
  try {
    busyAfter = 0;
    assert.match(await run('update','--scheduled'),/deferred/);
    busyAfter = Infinity;
    env.ROVE_TEST_GITHUB='download';
    archive();
    writeFileSync(join(home,filename),'corrupted');
    await assert.rejects(run('update'),/SHA-256 mismatch/);
    symlinkSync('../../outside',join(source,'bad'));
    archive();
    await assert.rejects(run('update'),/Unsafe release archive/);
    rmSync(join(source,'bad'));
    archive(11);
    await assert.rejects(run('update'),/schema changed/);
    archive();
    busyAfter = 1;
    assert.match(await run('update','--scheduled'),/deferred/);
    assert.equal(readRelease(app).tag,current.tag);
    assert.equal(actions().match(/restart rove.service/g).length,1);
    busyAfter = Infinity;
    waitingForCodex = 'after';
    await assert.rejects(run('update'),/Restored previous release/);
    assert.equal(readRelease(app).tag,current.tag);
    assert.equal(actions().match(/restart rove.service/g).length,3);
    waitingForCodex = 'never';
    assert.match(await run('update','--scheduled'),/Updated to v1.10.0/);
    assert.equal(readRelease(app).tag,tag);
    assert.match(await run('update'),/No newer/);
    writeFileSync(join(app,'release.json'),JSON.stringify(current));
    waitingForCodex = 'always';
    assert.match(await run('update'),/Updated to v1.10.0/);
    env.STATE='inactive';
    writeFileSync(join(app,'release.json'),JSON.stringify(current));
    assert.match(await run('update','--scheduled'),/Service stopped/);
    assert.match(await run('update'),/remains stopped/);
    assert.equal(actions().match(/restart rove.service/g).length,5);
    assert.equal(readFileSync(config,'utf8'),original);
    assert.equal(readFileSync(data,'utf8'),'private database');
    await run('uninstall');
    assert.ok(!existsSync(timer) && !existsSync(updater));
    assert.match(actions(),/disable --now rove-update.timer/);
    console.log('PASS: release selection, timer controls, verification, busy guard, rollback, scheduled and stopped updates');
  } finally { server.close(); }
}
