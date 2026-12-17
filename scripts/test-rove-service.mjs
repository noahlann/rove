import assert from 'node:assert/strict';
import {execFileSync, spawnSync} from 'node:child_process';
import {existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {dirname, join, resolve} from 'node:path';

const root = resolve(process.argv[2] || join(import.meta.dirname, '..'));
const home = mkdtempSync(join(tmpdir(), 'rove service '));
const command = join(home,'.local/bin/rove');
const config = join(home,'.config/rove/desktop.env');
const unit = join(home,'.config/systemd/user/rove.service');
const data = join(home,'.local/share/rove/desktop');
const env = {HOME:home, XDG_RUNTIME_DIR:home, PATH:[home,dirname(process.execPath),'/usr/bin','/bin'].join(':')};
const run = (...args) => execFileSync(existsSync(command) ? command : join(root,'rove'), args, {env,encoding:'utf8'});
const reject = (...args) => spawnSync(join(root,'rove'),args,{env,encoding:'utf8'}).stderr;
try {
  writeFileSync(join(home,'systemctl'),'#!/bin/sh\necho "$@" >> "$HOME/actions"\n',{mode:0o700});
  mkdirSync(dirname(unit),{recursive:true});
  writeFileSync(unit,'# custom service\n');
  assert.match(reject('install'), /Existing service left untouched/);
  assert.equal(readFileSync(unit,'utf8'),'# custom service\n');
  rmSync(unit);
  assert.match(reject('install','--origin','https://bad.example/path'),/HTTPS origin/);
  assert.ok(!existsSync(config));
  run('install','--origin','https://rove.example.com','--name','Test PC');
  const source = readFileSync(config,'utf8');
  assert.match(source,/ROVE_CODEX_MODE="shared"/);
  assert.equal(statSync(config).mode & 0o777,0o600);
  assert.match(readFileSync(unit,'utf8'),/RuntimeDirectoryMode=0700/);
  assert.match(readFileSync(join(home,'actions'),'utf8'),/--user enable rove.service\n--user restart rove.service/);
  assert.match(run('config'),/Test PC/);
  assert.match(run('status'),/Waiting for shared Codex/);
  assert.match(reject('pair','--control'),/interactive terminal/);
  assert.match(reject('install','--name','replacement'),/Existing config preserved/);
  writeFileSync(join(data,'rove.db'),'fixture');
  run('install');
  assert.equal(readFileSync(config,'utf8'),source);
  assert.ok(!readFileSync(unit,'utf8').includes('ROVE_TOKEN'));
  run('uninstall');
  assert.equal(readFileSync(config,'utf8'),source);
  assert.equal(readFileSync(join(data,'rove.db'),'utf8'),'fixture');
  assert.ok(!existsSync(unit) && !existsSync(command));
  assert.match(readFileSync(join(home,'actions'),'utf8'),/--user disable --now rove.service/);
  console.log('PASS: private installation, custom service guard, waiting, upgrade and uninstall with a mock systemctl');
} finally {
  rmSync(home,{recursive:true,force:true});
}
