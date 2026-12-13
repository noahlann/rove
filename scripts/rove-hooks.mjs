#!/usr/bin/env node
import {existsSync, lstatSync, readFileSync, writeFileSync, renameSync, mkdirSync, unlinkSync} from 'node:fs';
import {homedir} from 'node:os';
import {join, dirname, resolve} from 'node:path';
import {fileURLToPath} from 'node:url';
import {randomUUID} from 'node:crypto';
import {spawnSync} from 'node:child_process';

const [action='status',...selected]=process.argv.slice(2);
const home=homedir(), script=fileURLToPath(new URL('./rove-hook.mjs',import.meta.url));
const socket=process.env.ROVE_HOOK_SOCKET || resolve(dirname(script),'../.rove/emulator/hook.sock');
const profiles={
  claude:[process.env.CLAUDE_CONFIG_DIR||join(home,'.claude'),'settings.json',['SessionStart','Notification','PermissionRequest','Stop','StopFailure','SessionEnd']],
  codex:[process.env.CODEX_HOME||join(home,'.codex'),'hooks.json',['SessionStart','PermissionRequest','Stop']],
  grok:[process.env.GROK_HOME||join(home,'.grok'),'config.toml',['SessionStart','Notification','Stop','SessionEnd']],
};
if(!['install','status','remove'].includes(action)||selected.some(name=>!Object.hasOwn(profiles,name)))
  throw Error('Usage: rove-hooks.mjs install|remove|status [claude codex grok]');
if(!socket.startsWith('/')||Buffer.byteLength(socket)>107) throw Error('Invalid socket path');
process.umask(0o077);
const quote=s=>"'"+s.replaceAll("'","'\\''")+"'";
const begin='# BEGIN ROVE OBSERVER v1', end='# END ROVE OBSERVER v1';
function update(source,provider,events,install){
  const command=event=>[process.execPath,script,provider,event,socket,'--minimal'].map(quote).join(' ');
  if(provider==='grok'){
    const start=source.indexOf(begin),stop=source.indexOf(end);
    if((start===-1)!==(stop===-1)||start>stop||source.lastIndexOf(begin)!==start||source.lastIndexOf(end)!==stop)
      throw Error('Ambiguous Rove block; inspect Grok config');
    const block=begin+'\n'+events.map(event=>`[[hooks.${event}]]\n[[hooks.${event}.hooks]]\ntype = "command"\ncommand = ${JSON.stringify(command(event))}\ntimeout = 2\n`).join('')+end;
    if(start<0)return install?source+'\n'+block+'\n':source;
    const last=stop+end.length;
    if(install)return source.slice(0,start)+block+source.slice(last);
    return source.slice(0,start-(source[start-1]==='\n'?1:0))+source.slice(last+(source[last]==='\n'?1:0));
  }
  const config=source.trim()?JSON.parse(source):{};
  if(!config||typeof config!=='object'||Array.isArray(config))throw Error('Expected a JSON object');
  const hooks=config.hooks??={};
  if(typeof hooks!=='object'||Array.isArray(hooks))throw Error('Unexpected hooks format');
  for(const event of events){
    const groups=hooks[event]??[];
    if(!Array.isArray(groups))throw Error('Unexpected hook group');
    const mine=group=>group?.hooks?.length===1 && group.hooks[0].type==='command' &&
      group.hooks[0].command?.includes(quote(script)+' '+quote(provider)+' '+quote(event)+' ') &&
      group.hooks[0].command.endsWith(quote('--minimal'));
    const result=groups.filter(g=>!mine(g));
    if(install && !(event==='PermissionRequest'&&result.some(g=>g.hooks?.some(h=>h.command?.includes('rove-permission.mjs')))))
      result.push({hooks:[{type:'command',command:command(event),timeout:2}]});
    if(result.length)hooks[event]=result;
    else if(groups.length)delete hooks[event];
  }
  if(!Object.keys(hooks).length)delete config.hooks;
  if(!Object.keys(config).length)return '';
  return JSON.stringify(config,null,2)+'\n';
}

for(const provider of (selected.length?new Set(selected):Object.keys(profiles))){
  const [dir,name,events]=profiles[provider];
  if(action==='install' && spawnSync('which',[provider],{stdio:'ignore'}).status!==0){
    console.log(provider+': not installed, skipped');continue;
  }
  const path=join(dir,name);
  const stat=lstatSync(path,{throwIfNoEntry:false});
  if(stat && (!stat.isFile()||stat.size>1048576||stat.uid!==process.getuid()))throw Error('Not a private user config: '+path);
  const source=stat?readFileSync(path,'utf8'):'';
  let current,next;
  try{
    current=update(source,provider,events,false);
    next=update(source,provider,events,true);
  }catch{throw Error('Unsupported config format; unchanged: '+path);}
  const installed=provider==='grok'?source.includes(begin):source.includes(quote(script)+' '+quote(provider));
  if(action==='status'){console.log(provider+': '+(installed?(source===next?'configured':'review configuration'):'not configured'));continue;}
  if(action==='remove')next=current;
  if((action==='remove'&&!installed)||next===source){console.log(provider+': unchanged');continue;}
  if(provider==='grok' && spawnSync('python3',['-c','import sys,tomllib;tomllib.loads(sys.stdin.read())'],{input:next,stdio:['pipe','ignore','ignore']}).status!==0)
    throw Error('Grok TOML validation failed; unchanged');
  mkdirSync(dir,{recursive:true,mode:0o700});
  const tmp=path+'.rove-'+randomUUID();
  if(stat){
    const backup=join(home,'.config/rove/hook-backups');
    mkdirSync(backup,{mode:0o700,recursive:true});
    const dest=join(backup,provider+'-'+Date.now()+'-'+name);
    writeFileSync(dest,source,{mode:0o600,flag:'wx'});
    console.log(provider+': backup '+dest);
  }
  if((existsSync(path)?readFileSync(path,'utf8'):'')!==source)throw Error('Configuration changed during installation');
  if(next){
    writeFileSync(tmp,next,{flag:'wx',mode:0o600});
    renameSync(tmp,path);
  }else if(stat)unlinkSync(path);
  console.log(provider+': '+action+' '+path);
}
