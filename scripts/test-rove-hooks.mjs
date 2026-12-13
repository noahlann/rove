import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { readdirSync, mkdtempSync, mkdirSync, readFileSync, rmSync, statSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const home = mkdtempSync(join(tmpdir(), 'rove-hooks-'));
const runner = fileURLToPath(new URL('./rove-hooks.mjs',import.meta.url));
const run = action => execFileSync(process.execPath,[runner,action],{
  encoding:'utf8',
  env:{ HOME:home, PATH:home+':/usr/bin:/bin' },
});
const fixture = {hooks:{Stop:[{hooks:[{type:'command',command:'echo local'}]}]},keep:true};
const config = {
  claude: ['.claude/settings.json',JSON.stringify(fixture)],
  codex: ['.codex/hooks.json',JSON.stringify(fixture)],
  grok: ['.grok/config.toml','[preferences]\nkeep = true\n'],
};
try {
  for (const [name,[file,contents]] of Object.entries(config)) {
    symlinkSync('/bin/false',join(home,name));
    mkdirSync(join(home,'.'+name));
    writeFileSync(join(home,file),contents);
  }
  run('install');
  assert.equal(run('status').match(/: configured/g)?.length,3);
  assert.equal(run('install').match(/: unchanged/g)?.length,3);
  const dir = join(home,'.config/rove/hook-backups');
  assert.equal(readdirSync(dir).length,3);
  for (const file of readdirSync(dir)) assert.equal(statSync(join(dir,file)).mode & 0o777,0o600);
  for (const [file] of Object.values(config)) {
    const text = readFileSync(join(home,file),'utf8');
    assert.match(text,/--minimal/);
    assert.doesNotMatch(text,/rove-permission/);
  }
  run('remove');
  assert.equal(run('status').match(/: not configured/g)?.length,3);
  for (const [file,contents] of Object.values(config)) {
    const saved = readFileSync(join(home,file),'utf8');
    if(file.endsWith('.json')) assert.deepEqual(JSON.parse(saved),fixture);
    else assert.equal(saved,contents);
  }
  console.log('PASS: read-only hooks, idempotence, private backups, preserving unrelated user settings');
} finally {
  rmSync(home,{recursive:true,force:true});
}
