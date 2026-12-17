#!/usr/bin/env node
import {accessSync, constants, copyFileSync, cpSync, existsSync, lstatSync, mkdirSync, mkdtempSync, openSync,
  readFileSync, readlinkSync, renameSync, rmSync, statSync, symlinkSync, unlinkSync, writeFileSync} from 'node:fs';
import {execFileSync} from 'node:child_process';
import {homedir} from 'node:os';
import {basename, dirname, join, resolve} from 'node:path';
import {parseArgs, parseEnv} from 'node:util';
import {setTimeout as sleep} from 'node:timers/promises';
import {configPath, dataDir, desktopRequest, settings, sharedReady, showQR} from './desktop-service.mjs';
import {downloadRelease, latestTag, newer, readRelease, sourceRelease} from './rove-update.mjs';

const root = resolve(import.meta.dirname, '..');
const home = homedir();
const app = join(home, '.local/lib/rove');
const bin = join(home, '.local/bin/rove');
const unit = join(process.env.XDG_CONFIG_HOME || join(home,'.config'), 'systemd/user/rove.service');
const marker = '# Managed by rove install v1';
const timer = join(dirname(unit),'rove-update.timer');
const updater = join(dirname(unit),'rove-update.service');
const [action='help', ...args] = process.argv.slice(2);
const usage = [
  'Rove desktop for Linux / WSL with systemd --user (Node.js 22.12+)',
  './rove install [--workspace DIR] [--origin https://HOST] [--name NAME]',
  'rove status | config | start | stop | restart | logs | uninstall',
  'rove update [--check]    Install or check the latest stable GitHub release',
  'rove auto-update on|off|status    Daily when idle (off by default)',
  'rove pair [--control]     Single-use QR, read-only by default',
  'rove hooks status|install|remove [codex|claude|grok]',
  'Config: '+configPath+'  (edit, then run rove restart)',
  'By default Rove waits for the existing shared Codex daemon.',
].join('\n');

const exists = path => Boolean(lstatSync(path, {throwIfNoEntry:false}));
const mkdir = dir => mkdirSync(dir, {recursive:true,mode:0o700});
const managed = (path=unit) => exists(path) && lstatSync(path).isFile() && readFileSync(path,'utf8').startsWith(marker+'\n');
function systemctl(...args) {
  return execFileSync('systemctl', ['--user', ...args], {
    encoding:'utf8', stdio:['ignore','pipe','inherit'], timeout:35000,
  }).trim();
}

function lockInstallation() {
  mkdir(dirname(app));
  // flock acts on the inherited file description. Keep it open until this CLI exits.
  const lock = openSync(app+'.lock',constants.O_CREAT|constants.O_RDWR|constants.O_NOFOLLOW,0o600);
  try { execFileSync('flock',['-n','3'],{stdio:['ignore','ignore','inherit',lock]}); }
  catch (e) {
    if (e.status===1) throw Error('Another Rove service operation is in progress.');
    throw e;
  }
}

function checkOwnership() {
  if (exists(unit) && !managed())
    throw Error('Existing service left untouched: '+unit+'. Use systemctl --user status rove.');
  if (exists(bin) && (!lstatSync(bin).isSymbolicLink() || readlinkSync(bin)!==join(app,'rove')))
    throw Error('Existing command left untouched: '+bin);
  const stamp = join(app,'.installed-by-rove');
  if (exists(app) && (!lstatSync(app).isDirectory() || !existsSync(stamp) || readFileSync(stamp,'utf8')!==marker))
    throw Error('Existing directory left untouched: '+app);
  const loaded = systemctl('show','rove.service','-p','FragmentPath','--value');
  if (loaded && loaded!==unit) throw Error('Another rove.service is installed: '+loaded);
}

function installedRelease() {
  checkOwnership();
  if (!managed() || !exists(app) || !exists(bin)) throw Error('Run ./rove install first.');
  if (process.platform!=='linux' || !['x64','arm64'].includes(process.arch))
    throw Error('Online updates require Linux x64 or ARM64.');
  return readRelease(app);
}

function autoUpdate(mode) {
  if (!['on','off','status'].includes(mode)) throw Error(usage);
  for (const path of [timer,updater]) {
    const loaded = systemctl('show',basename(path),'-p','FragmentPath','--value');
    if ((exists(path) && !managed(path)) || (loaded && loaded!==path))
      throw Error('Custom update unit left untouched: '+(loaded || path));
  }
  if (mode==='status') {
    const state = managed(timer) && systemctl('show','rove-update.timer','-p','UnitFileState','-p','ActiveState','-p','NextElapseUSecRealtime');
    console.log('Automatic updates: '+(state && /^UnitFileState=enabled$/m.test(state) ? 'on' : 'off'));
    if (state) console.log(state);
    return;
  }
  if (mode==='off') {
    if (managed(timer)) {
      systemctl('disable','--now','rove-update.timer');
      unlinkSync(timer);
    }
    if (managed(updater)) unlinkSync(updater);
    systemctl('daemon-reload');
    return console.log('Automatic updates: off');
  }
  const node = dirname(process.execPath);
  if (/["\\%\r\n]/.test(node)) throw Error('Unsupported Node path');
  writeFileSync(updater,[
    marker,'[Unit]','Description=Update Rove from GitHub Releases','',
    '[Service]','Type=oneshot','UMask=0077','TimeoutStartSec=10min',
    'Environment="PATH='+node+':/usr/local/bin:/usr/bin:/bin"',
    'ExecStart=%h/.local/lib/rove/rove update --scheduled','',
  ].join('\n'));
  writeFileSync(timer,[
    marker,'[Unit]','Description=Check for Rove updates daily','',
    '[Timer]','OnCalendar=daily','RandomizedDelaySec=1h','Persistent=true','',
    '[Install]','WantedBy=timers.target','',
  ].join('\n'));
  systemctl('daemon-reload');
  systemctl('enable','--now','rove-update.timer');
  console.log('Automatic updates: on (daily). Check with rove auto-update status.');
}

function makeConfig(values) {
  const workspace = resolve(values.workspace || process.env.ROVE_WORKSPACE_ROOT || join(dataDir,'workspace'));
  const fields = {
    ROVE_WORKSPACE_ROOT:workspace, ROVE_PUBLIC_ORIGIN:values.origin ?? process.env.ROVE_PUBLIC_ORIGIN ?? '',
    ROVE_MACHINE_NAME:values.name ?? process.env.ROVE_MACHINE_NAME ?? '',
    ROVE_CODEX_MODE:'shared', ROVE_CODEX_AUDIO:'0',
  };
  if (process.env.CODEX_HOME) fields.CODEX_HOME = resolve(process.env.CODEX_HOME);
  let source = '# Restart with rove restart after editing. Use absolute paths. Push settings go in push.env.\n';
  for (const [key,value] of Object.entries(fields)) {
    if (/[\x00-\x1f]/.test(value)) throw Error('Invalid value for '+key);
    const line = key+'='+JSON.stringify(value)+'\n';
    if (parseEnv(line)[key] !== value) throw Error('Unsupported characters in '+key);
    source += line;
  }
  return source;
}

function serviceUnit() {
  const paths = [dirname(process.execPath), '%h/.local/bin','%h/.cargo/bin','/usr/local/bin','/usr/bin','/bin'];
  const distro = process.env.WSL_DISTRO_NAME;
  if (distro) paths.push('/mnt/c/Windows/System32','/mnt/c/Windows/System32/WindowsPowerShell/v1.0');
  if (/["\\%\r\n]/.test(dirname(process.execPath)+(distro||''))) throw Error('Unsupported Node path or WSL name');
  return [
    marker, '[Unit]', 'Description=Rove desktop service', '',
    '[Service]', 'Type=exec', 'WorkingDirectory=%h/.local/lib/rove',
    'Environment="PATH='+paths.join(':')+'"',
    ...(distro ? ['Environment="WSL_DISTRO_NAME='+distro+'"','Environment=WSL_INTEROP=/run/WSL/1_interop'] : []),
    'RuntimeDirectory=rove-desktop', 'RuntimeDirectoryMode=0700', 'UMask=0077',
    'ExecStart=%h/.local/lib/rove/scripts/rove-desktop start --service',
    'Restart=always','RestartSec=5s','KillMode=mixed','TimeoutStopSec=20s','',
    '[Install]','WantedBy=default.target','',
  ].join('\n');
}

function prepareRuntime(from, stage) {
  const release = exists(join(from,'Cargo.toml')) && !exists(join(from,'release.json'))
    ? sourceRelease(from) : readRelease(from);
  const daemon = ['rove-daemon','target/release/rove-daemon','target/debug/rove-daemon']
    .map(path=>join(from,path)).find(path=>existsSync(path));
  if (!daemon) throw Error('Extract the Linux release or build rove-daemon first.');
  accessSync(daemon, constants.X_OK);
  execFileSync(daemon,['--help'],{timeout:5000});
  // Copy only the runtime, never a checkout, local credentials or a previous database.
  for (const file of ['rove','scripts/rove-desktop','scripts/rove-service.mjs','scripts/rove-update.mjs',
    'scripts/desktop-service.mjs','scripts/run-emulator.mjs','scripts/rove-hooks.mjs','scripts/rove-hook.mjs',
    'apps/mobile/ohos/AppScope/app.json5']) {
    mkdir(dirname(join(stage,file)));
    copyFileSync(join(from,file),join(stage,file));
  }
  copyFileSync(daemon,join(stage,'rove-daemon'));
  if (existsSync(join(from,'client'))) cpSync(join(from,'client'),join(stage,'client'),{recursive:true});
  writeFileSync(join(stage,'release.json'),JSON.stringify(release)+'\n');
  writeFileSync(join(stage,'.installed-by-rove'),marker);
  execFileSync(join(stage,'rove'),['--help'],{timeout:5000});
}

function swapRuntime(stage) {
  const previous = stage+'.previous';
  if (exists(app)) renameSync(app,previous);
  try { renameSync(stage,app); }
  catch (e) {
    if (exists(previous)) renameSync(previous,app);
    throw e;
  }
  return previous;
}

function install() {
  const {values} = parseArgs({args, options:{
    workspace:{type:'string'}, origin:{type:'string'}, name:{type:'string'},
  }});
  checkOwnership();
  const fresh = !exists(configPath);
  if (!fresh && Object.keys(values).length)
    throw Error('Existing config preserved. Edit '+configPath+' and run rove restart.');
  const source = fresh ? makeConfig(values) : readFileSync(configPath,'utf8');
  const config = settings(source);
  if (config.workspace===app || config.workspace.startsWith(app+'/'))
    throw Error('Choose a workspace outside the installation directory.');
  if (config.workspace===join(dataDir,'workspace')) mkdir(config.workspace);
  if (!statSync(config.workspace).isDirectory()) throw Error('Invalid workspace: '+config.workspace);
  const service = serviceUnit();
  for (const path of [bin,unit,configPath,app]) mkdir(dirname(path));
  const stage = mkdtempSync(app+'.tmp-');
  try {
    prepareRuntime(root,stage);
    if (fresh) writeFileSync(configPath,source,{mode:0o600,flag:'wx'});
    const previous = swapRuntime(stage);
    if (!exists(bin)) symlinkSync(join(app,'rove'),bin);
    writeFileSync(unit,service);
    systemctl('daemon-reload');
    systemctl('enable','rove.service');
    systemctl('restart','rove.service');
    rmSync(previous,{force:true,recursive:true});
  } finally {
    rmSync(stage,{force:true,recursive:true});
  }
  console.log('Installed '+bin+'\nConfig: '+configPath+'\nData: '+dataDir);
  console.log('If rove is not on PATH, run: export PATH="$HOME/.local/bin:$PATH"');
  if (!sharedReady(config)) console.log('Waiting for shared Codex at '+config.control);
  console.log('Check with rove status. Run rove pair in a terminal after setting ROVE_PUBLIC_ORIGIN.');
}

async function requestWhenReady(scope, attempts=20) {
  for (let i=0; ; i++) {
    try { return await desktopRequest(scope); }
    catch (e) {
      // Only retry a failed connection, never a request that could have issued a ticket.
      if (e.syscall!=='connect' || i>=attempts) throw e;
      await sleep(250);
    }
  }
}

async function updateWindow(tag) {
  const state = systemctl('show','rove.service','-p','ActiveState','--value');
  if (state==='inactive') return {running:false};
  if (state!=='active') return {defer:'Service is '+state+'.'};
  const config = settings();
  const status = await desktopRequest();
  if (status.release!==tag) return {defer:'Running version differs from the installed version.'};
  if (config.mode!=='shared' || (!status.waiting && status.mode!=='shared_codex'))
    return {defer:'Managed or auto mode. Stop Rove when safe, then run rove update and rove start.'};
  if (!status.waiting && (!status.connected || status.busy!==false))
    return {defer:'Codex is disconnected, running a task or waiting for input.'};
  return {running:true,waiting:status.waiting};
}

async function activate(stage,tag,window) {
  const previous = swapRuntime(stage);
  try {
    if (window.running) {
      systemctl('restart','rove.service');
      const status = await requestWhenReady(undefined,80);
      const ready = status.waiting ? window.waiting : status.connected && status.mode==='shared_codex';
      if (status.release!==tag || !ready)
        throw Error('Updated service did not become ready.');
    }
  } catch (error) {
    renameSync(app,stage);
    renameSync(previous,app);
    try { systemctl('restart','rove.service'); }
    catch (restart) { throw Error('Restored previous files but restart failed. '+restart.message); }
    throw Error('Update failed. Restored previous release. '+error.message);
  }
  rmSync(previous,{recursive:true});
}

async function update() {
  const {values} = parseArgs({args,options:{check:{type:'boolean'},scheduled:{type:'boolean'}}});
  if (values.check && values.scheduled) throw Error(usage);
  const current = installedRelease();
  if (values.scheduled && (!managed(timer) || !managed(updater))) throw Error('Automatic updates are disabled.');
  const tag = await latestTag();
  console.log('Installed: '+current.tag+(current.source?' (source)':'')+' | GitHub: '+tag);
  if (!newer(current,tag)) return console.log('No newer release.');
  if (values.check) return console.log('Update available. Run rove update.');
  const defer = reason=>{
    if (!values.scheduled) process.exitCode = 1;
    console.log('Update deferred. '+reason);
  };
  const before = await updateWindow(current.tag);
  if (before.defer) return defer(before.defer);
  if (!before.running && values.scheduled) return defer('Service stopped.');
  const download = mkdtempSync(app+'.download-');
  let stage;
  try {
    console.log('Downloading and verifying '+tag+' for linux-'+process.arch+'...');
    const from = await downloadRelease(download,current,tag);
    stage = mkdtempSync(app+'.tmp-');
    prepareRuntime(from,stage);
    // A new turn or approval may have arrived during the download.
    if (installedRelease().tag!==current.tag) throw Error('Installation changed during download.');
    const after = await updateWindow(current.tag);
    if (after.defer || before.running!==after.running) return defer(after.defer || 'Service state changed.');
    await activate(stage,tag,after);
    console.log('Updated to '+tag+(after.running ? '.' : '. Service remains stopped.'));
  } finally {
    if (stage) rmSync(stage,{force:true,recursive:true});
    rmSync(download,{force:true,recursive:true});
  }
}

async function main() {
  if (['help','--help','-h'].includes(action)) return console.log(usage);
  process.umask(0o077);
  if (['install','start','restart','stop','uninstall','update','auto-update'].includes(action))
    lockInstallation();
  if (action==='update') return update();
  if (action==='auto-update') {
    if (args.length>1) throw Error(usage);
    installedRelease();
    return autoUpdate(args[0] || 'status');
  }
  if (action==='install') return install();
  if (action==='config') {
    const local = join(root,'.rove/desktop.env');
    if (!exists(configPath) && existsSync(local)) {
      const env = parseEnv(readFileSync(local,'utf8'));
      console.log('Foreground config: '+local);
      for (const key of ['ROVE_PUBLIC_ORIGIN','ROVE_MACHINE_NAME','ROVE_CODEX_AUDIO'])
        if (env[key]!==undefined) console.log(key+'='+JSON.stringify(env[key]));
      if (exists(unit)) console.log('Service settings: '+unit);
      return;
    }
    if (!exists(configPath)) return console.log('Run ./rove install to create '+configPath);
    const config = settings();
    console.log('Config: '+configPath+'\nData: '+dataDir);
    for (const [key,value] of Object.entries({
      ROVE_WORKSPACE_ROOT:config.workspace, ROVE_PUBLIC_ORIGIN:config.origin || '',
      ROVE_MACHINE_NAME:config.name || '', ROVE_CODEX_MODE:config.mode,
      ROVE_CODEX_AUDIO:config.audio, CODEX_HOME:config.codexHome,
    })) console.log(key+'='+JSON.stringify(value));
    return;
  }
  if (action==='hooks') {
    const {codexHome} = settings();
    return execFileSync(process.execPath,[join(app,'scripts/rove-hooks.mjs'),...args],{
      stdio:'inherit',env:{...process.env,CODEX_HOME:codexHome,ROVE_HOOK_SOCKET:join(dataDir,'hook.sock')},
    });
  }
  if (action==='pair') {
    const {values} = parseArgs({args,options:{control:{type:'boolean'}}});
    if (!process.stdin.isTTY || !process.stdout.isTTY) throw Error('Pairing requires an interactive terminal.');
    const scope = values.control ? 'control' : 'read';
    const result = await requestWhenReady(scope);
    console.clear();
    console.log(result.origin+' | '+scope+' | single use, 5 min. Press Enter to hide.');
    showQR(result.rows);
    const timer = setTimeout(finish, Math.max(0,result.expires-Date.now()));
    function finish() { clearTimeout(timer); process.stdin.pause(); console.clear(); }
    process.stdin.once('data',finish);
    process.once('SIGINT',finish);
    return;
  }
  if (args.length) throw Error(usage);
  if (action==='logs') return execFileSync('journalctl',['--user','-u','rove.service','-n','50','--no-pager'],{stdio:'inherit'});
  if (action==='status') {
    const state = systemctl('show','rove.service','-p','ActiveState','-p','UnitFileState','-p','FragmentPath');
    console.log(state);
    if (!managed()) {
      if (!/^FragmentPath=.+/m.test(state)) return console.log('Run ./rove install first.');
      console.log('Custom service. Inspect its Codex connection with rove logs.');
      return;
    }
    if (exists(join(app,'release.json'))) console.log('Rove '+readRelease(app).tag);
    if (/^ActiveState=(inactive|failed|deactivating)$/m.test(state)) {
      process.exitCode = 1;
      return console.log('Service stopped. Run rove start or check rove logs.');
    }
    const config = settings();
    if (!sharedReady(config)) return console.log('Waiting for shared Codex at '+config.control);
    const v = await requestWhenReady();
    if (v.waiting) return console.log('Waiting for shared Codex at '+config.control);
    console.log('Codex '+v.version+' | '+v.mode+' | connected='+v.connected+' | history='+v.history+' | current='+v.current);
    if (!v.connected) process.exitCode = 1;
    return;
  }
  if (!['start','restart','stop','uninstall'].includes(action)) throw Error(usage);
  checkOwnership();
  if (!exists(unit)) throw Error('Run ./rove install first.');
  if (action!=='uninstall') return systemctl(action,'rove.service');
  if (managed(timer) || managed(updater)) autoUpdate('off');
  systemctl('disable','--now','rove.service');
  unlinkSync(unit);
  systemctl('daemon-reload');
  if (exists(bin)) unlinkSync(bin);
  rmSync(app,{recursive:true,force:true});
  console.log('Rove removed. Preserved '+configPath+' and '+dataDir);
}

main().catch(error=>{
  console.error('Rove: '+(error.code==='ECONNREFUSED' || error.syscall==='connect'
    ? 'Service not ready. Check rove status and rove logs.' : error.message));
  process.exitCode = 1;
});
