import {readFile, writeFile, mkdir, mkdtemp, rename, rm} from 'node:fs/promises';
import {createHash} from 'node:crypto';
import {dirname, join, resolve} from 'node:path';

const root = resolve(import.meta.dirname, '../../..');
const engine = join(root, '.rove/toolchains/flutter-3.35.7/bin/cache/flutter_web_sdk/lib/_engine/engine/font_fallback_data.dart');
const source = await readFile(engine, 'utf8');
// CanvasKit can select HK shards for mixed Chinese text regardless of UI locale.
const paths = [...source.matchAll(/NotoFont\(\s*'([^']+)',\s*'([^']+)'/g)]
  .map(([,name,path])=>({name,path}))
  .filter(({path})=>/^(notosanssc|notosanshk|notocoloremoji|notosanssymbols2?|notosansmath|notosans)\//.test(path));
paths.push({name:'Roboto',path:'roboto/v32/KFOmCnqEu92Fr1Me4GZLCzYlKw.woff2'});
if (paths.length !== 232) throw Error('Review the pinned Flutter fallback inventory before updating fonts');
const destination = join(root,'apps/mobile/web/font-fallback');
const extend = process.argv.includes('--extend');
const previous = extend ? JSON.parse(await readFile(join(destination,'provenance.json'),'utf8')) : null;
const existing = new Map((previous?.fonts || []).map(item=>[item.path,item]));
const staging = await mkdtemp(join(root,'.rove/font-fallback-'));
const output = join(staging,'fonts');
await mkdir(output);
let total=0;
async function download(url,limit) {
  const response=await fetch(url,{redirect:'error',signal:AbortSignal.timeout(30000)});
  if(!response.ok)throw Error(`${response.status}: ${url}`);
  const chunks=[];let size=0;
  for await(const chunk of response.body){size+=chunk.length;if(size>limit)throw Error('Font resource exceeds budget');chunks.push(chunk)}
  return Buffer.concat(chunks);
}
try {
  let next=0;const records=[];
  await Promise.all(Array.from({length:6},async()=>{
    while(next<paths.length){
      const item=paths[next++],url=`https://fonts.gstatic.com/s/${item.path}`;
      const known=existing.get(item.path);
      const data=known ? await readFile(join(destination,item.path)) : await download(url,2*1024*1024);
      if(known && createHash('sha256').update(data).digest('hex')!==known.sha256)throw Error(`Existing font changed: ${item.path}`);
      total+=data.length;
      if(total>24*1024*1024)throw Error('Fallback inventory exceeds 24 MiB');
      const target=join(output,item.path);await mkdir(dirname(target),{recursive:true});await writeFile(target,data);
      records.push({...item,url,bytes:data.length,sha256:createHash('sha256').update(data).digest('hex')});
    }
  }));
  const licenses=[];
  for(const family of ['notosanssc','notosanshk','notocoloremoji','notosans','notosansmath','notosanssymbols','notosanssymbols2']){
    const data=extend ? await readFile(join(destination,`${family}-OFL.txt`)) : await download(`https://raw.githubusercontent.com/google/fonts/main/ofl/${family}/OFL.txt`,32768);
    await writeFile(join(output,`${family}-OFL.txt`),data);licenses.push(`${family}\n\n${data.toString()}`);
  }
  await writeFile(join(output,'ROBOTO-LICENSE'),await readFile(join(root,'apps/mobile/assets/fonts/ROBOTO-LICENSE')));
  records.sort((a,b)=>a.path.localeCompare(b.path));
  await writeFile(join(output,'provenance.json'),JSON.stringify({flutter:'3.35.7',flutter_commit:'adc901062556672b4138e18a4dc62a4be8f4b3c2',engine_inventory_sha256:createHash('sha256').update(source).digest('hex'),total_bytes:total,fonts:records},null,2)+'\n');
  if(extend)await rename(destination,join(staging,'previous'));
  try{await rename(output,destination)}catch(error){if(extend)await rename(join(staging,'previous'),destination);throw error}
  await writeFile(join(root,'apps/mobile/assets/fonts/NOTO-LICENSE'),licenses.join('\n\n'));
  console.log(JSON.stringify({fonts:records.length,bytes:total,source:'pinned Flutter engine fallback inventory'}));
}finally{await rm(staging,{recursive:true,force:true})}
