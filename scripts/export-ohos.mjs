import { cpSync, mkdirSync, existsSync, writeFileSync, readFileSync, copyFileSync, unlinkSync } from 'node:fs';
import { resolve, dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { execFileSync } from 'node:child_process';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const source = join(root, 'apps/mobile/ohos');
const arch = process.argv[3] ?? 'x64';
if (!process.argv[2] || !['arm64','x64'].includes(arch)) {
  throw Error('Usage: node scripts/export-ohos.mjs WINDOWS_PROJECT [arm64|x64]');
}
const abi = arch === 'arm64' ? 'arm64-v8a' : 'x86_64';
const rustArch = arch === 'arm64' ? 'aarch64' : 'x86_64';
const out = resolve(process.argv[2]);
const marker = join(out, '.rove-generated');
if (existsSync(out) && !existsSync(marker)) throw Error('Refusing to replace an existing project');
mkdirSync(out, {recursive:true});
writeFileSync(marker, 'Rove WSL export: ' + arch + '\n');
const write = (name, content) => {
  const dest = join(out, name);
  mkdirSync(dirname(dest), {recursive:true});
  writeFileSync(dest, content);
};
const copy = (from, to) => cpSync(from, join(out, to), {recursive:true});
const json = (name, data) => write(name, JSON.stringify(data, null, 2) + '\n');
const stage = join(root, '.rove/ohos-assemble/build/rove-ohos-' + arch);
const flutterBin = process.env.ROVE_OHOS_FLUTTER
  ? dirname(resolve(process.env.ROVE_OHOS_FLUTTER))
  : join(root, '.rove/toolchains/flutter-ohos-3.35.7/bin');
const har = join(flutterBin, 'cache/artifacts/engine/ohos-' + arch + '-release/flutter.har');
const harName = 'flutter-' + arch + '.har';
const app = join(stage,abi,'app.so');
const ffi = join(root,'target',rustArch+'-unknown-linux-ohos/release/librove_ffi.so');
if (![har,app,ffi,join(stage,'flutter_assets')].every(path => existsSync(path))) {
  throw Error('Missing build artifacts. Run bash scripts/assemble-ohos.sh ' + arch);
}
for (const item of ['AppScope','entry/src/main','entry/hvigorfile.ts','entry/build-profile.json5']) {
  copy(join(source,item), item);
}
if (!existsSync(join(out, 'build-profile.json5'))) {
  const profile = JSON.parse(readFileSync(join(source,'build-profile.json5'),'utf8').replace(/,(\s*[}\]])/g,'$1'));
  profile.app.products[0].targetSdkVersion = '26.0.1';
  json('build-profile.json5',profile);
}
json('hvigor/hvigor-config.json5',{modelVersion:'26.0.1',dependencies:{}});
const version = JSON.parse(readFileSync(join(source, 'AppScope/app.json5'), 'utf8')).app.versionName;
json('oh-package.json5',{modelVersion:'26.0.1',name:'rove',version,dependencies:{}});
json('entry/oh-package.json5',{name:'entry',version,dependencies:{'@ohos/flutter_ohos':'file:./har/'+harName}});
write('hvigorfile.ts', "import { appTasks } from '@ohos/hvigor-ohos-plugin';\nexport default { system: appTasks, plugins: [] };\n");
// All platforms use the in-tree MethodChannel. There are no third-party native plugins.
const ability = 'entry/src/main/ets/entryability/EntryAbility.ets';
write(ability,readFileSync(join(source,ability),'utf8').split('\n').filter(l=>!l.includes('GeneratedPluginRegistrant')).join('\n'));
copy(har,'entry/har/'+harName);
copy(app,'entry/libs/'+abi+'/libapp.so');
copy(ffi,'entry/libs/'+abi+'/librove_ffi.so');
// Hvigor packages every ABI under entry/libs, even if its engine is absent.
for (const name of ['libapp.so','librove_ffi.so']) {
  const stale = join(out,'entry/libs',arch === 'arm64' ? 'x86_64' : 'arm64-v8a',name);
  if (existsSync(stale)) unlinkSync(stale);
}
copy(join(stage,'flutter_assets'),'entry/src/main/resources/rawfile/flutter_assets');
copyFileSync(join(root,'scripts/hap-windows.cmd'),join(out,'hap-windows.cmd'));
const mode = process.env.ROVE_HAP_MODE ?? 'debug';
if (!['debug', 'release'].includes(mode)) throw Error('Invalid ROVE_HAP_MODE');
execFileSync('cmd.exe',['/d','/c','hap-windows.cmd',mode],{cwd:out,stdio:'inherit'});
