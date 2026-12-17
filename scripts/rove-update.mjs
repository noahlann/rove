import {execFileSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {createReadStream, createWriteStream, readFileSync, readdirSync, statSync} from 'node:fs';
import {join} from 'node:path';
import {pipeline} from 'node:stream/promises';
import {createGunzip} from 'node:zlib';

const releases = 'https://github.com/noahlann/rove/releases';
const maxArchive = 128 * 1024 * 1024;
const maxUnpacked = 512 * 1024 * 1024;

// Rove's installer-only revisions share the Cargo version and archive name.
export function version(tag) {
  if (typeof tag!=='string' || tag.length>64) throw Error('Invalid release tag.');
  const match = /^v(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:\+install\.([1-9]\d*))?$/.exec(tag);
  if (!match) throw Error('Expected a stable Rove tag (vX.Y.Z or vX.Y.Z+install.N).');
  const parts = match.slice(1).map(n=>Number(n || 0));
  if (!parts.every(Number.isSafeInteger)) throw Error('Invalid release version.');
  return parts;
}

export function readRelease(root) {
  const file = join(root,'release.json');
  const stat = statSync(file,{throwIfNoEntry:false});
  if (!stat?.isFile() || stat.size>4096)
    throw Error('Missing or invalid release.json. Run ./rove install from an updatable Linux package.');
  const info = JSON.parse(readFileSync(file,'utf8'));
  version(info?.tag);
  if (info.arch !== process.arch || !Number.isSafeInteger(info.schema) || info.schema < 1)
    throw Error('Invalid Rove release architecture or schema.');
  return info;
}

export function sourceRelease(root) {
  const tag = 'v'+/^version = "(.+)"$/m.exec(readFileSync(join(root,'Cargo.toml'),'utf8'))?.[1];
  version(tag);
  const migrations = readdirSync(join(root,'crates/rove-store/migrations')).filter(name=>/^\d+_.*\.sql$/.test(name));
  if (!migrations.length) throw Error('Missing Rove schema migrations.');
  return {tag,arch:process.arch,schema:Math.max(...migrations.map(name=>parseInt(name,10))),source:true};
}

export function newer(current, tag) {
  const installed = version(current.tag);
  const remote = version(tag);
  // An untagged checkout can already include all repacks of its base version.
  for (let i=0; i<(current.source ? 3 : 4); i++) {
    if (remote[i] !== installed[i]) return remote[i] > installed[i];
  }
  return false;
}

async function get(url, signal) {
  return fetch(url,{signal,redirect:'manual',headers:{'User-Agent':'rove-updater'}});
}

export async function latestTag() {
  const response = await get(releases+'/latest',AbortSignal.timeout(15000));
  await response.body?.cancel();
  const prefix = releases+'/tag/';
  const location = response.headers.get('location');
  if (response.status !== 302 || !location?.startsWith(prefix))
    throw Error('Could not resolve the latest GitHub release (HTTP '+response.status+').');
  const tag = decodeURIComponent(location.slice(prefix.length));
  version(tag);
  return tag;
}

async function asset(tag, name, timeout) {
  const signal = AbortSignal.timeout(timeout);
  let response = await get(releases+'/download/'+encodeURIComponent(tag)+'/'+name,signal);
  if (response.status === 302) {
    await response.body?.cancel();
    const url = new URL(response.headers.get('location'));
    if (url.origin !== 'https://release-assets.githubusercontent.com' || url.username || url.password)
      throw Error('Unexpected GitHub asset redirect.');
    response = await get(url,signal);
  }
  if (response.status !== 200 || !response.body) {
    await response.body?.cancel();
    throw Error('GitHub download failed for '+name+' (HTTP '+response.status+').');
  }
  return response.body;
}

function limit(bytes, hash) {
  return async function* (source) {
    for await (const chunk of source) {
      bytes -= chunk.length;
      if (bytes < 0) throw Error('Release exceeds size limit.');
      hash?.update(chunk);
      yield chunk;
    }
  };
}

function extract(archive, dir, name) {
  const tar = (...args)=>execFileSync('tar',args,{
    cwd:dir,env:{PATH:process.env.PATH,LC_ALL:'C'},encoding:'utf8',timeout:30000,maxBuffer:2*1024*1024,
  });
  // Check the same bounded, private tar file we extract. Reject links, devices,
  // ambiguous filenames and paths outside the single expected package root.
  const listing = tar('--list','--verbose','--numeric-owner','--quoting-style=escape','--file',archive);
  let size = 0;
  const entries = listing.trimEnd().split('\n');
  if (entries.length > 10000) throw Error('Too many release files.');
  for (const entry of entries) {
    const row = /^[-d]\S+\s+\d+\/\d+\s+(\d+)\s+\S+\s+\S+\s+([a-zA-Z0-9._/-]+)$/.exec(entry);
    if (!row || !row[2].startsWith(name+'/') || row[2].split('/').includes('..'))
      throw Error('Unsafe release archive entry.');
    size += Number(row[1]);
    if (size > maxUnpacked) throw Error('Release exceeds size limit.');
  }
  tar('--extract','--no-same-owner','--no-same-permissions','--keep-old-files','--file',archive);
}

export async function downloadRelease(dir, current, tag) {
  const name = 'rove-'+version(tag).slice(0,3).join('.')+'-linux-'+process.arch;
  const filename = name+'.tar.gz';
  let sums = '';
  for await (const chunk of limit(65536)(await asset(tag,'SHA256SUMS',15000)))
    sums += Buffer.from(chunk).toString('latin1');
  const matches = sums.split(/\r?\n/).map(line=>/^([a-f0-9]{64}) [ *](.+)$/.exec(line))
    .filter(match=>match?.[2]===filename);
  if (matches.length!==1) throw Error('Missing or ambiguous SHA256SUMS entry for '+filename);
  const hash = createHash('sha256');
  const tmp = join(dir,'download.gz');
  await pipeline(await asset(tag,filename,120000),limit(maxArchive,hash),createWriteStream(tmp,{flags:'wx'}));
  if (hash.digest('hex')!==matches[0][1]) throw Error('SHA-256 mismatch for '+filename);
  const archive = join(dir,'download.tar');
  await pipeline(createReadStream(tmp),createGunzip(),limit(maxUnpacked),createWriteStream(archive,{flags:'wx'}));
  extract(archive,dir,name);
  const root = join(dir,name);
  const release = readRelease(root);
  if (release.tag !== tag || release.source) throw Error('Release metadata does not match '+tag);
  if (release.schema !== current.schema)
    throw Error('Database schema changed. Back up your data and run ./rove install from the new package.');
  return root;
}
