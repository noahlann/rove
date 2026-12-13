import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { performance } from 'node:perf_hooks';

const path = process.argv[2];
assert(path, 'Pass the release rove_core.wasm path');
const {instance} = await WebAssembly.instantiate(await readFile(path), {});
const core = instance.exports, handle = core.rove_client_open(), encoder = new TextEncoder(), decoder = new TextDecoder();
function apply(frame) {
  const bytes = encoder.encode(JSON.stringify(frame)), pointer = core.rove_alloc(bytes.length);
  new Uint8Array(core.memory.buffer,pointer,bytes.length).set(bytes);
  const status = core.rove_web_apply(handle,pointer,bytes.length);
  const value = decoder.decode(new Uint8Array(core.memory.buffer,core.rove_result_ptr(),core.rove_result_len()));
  assert.equal(status,0,value);
  return value;
}
try {
  apply({type:'select',task_id:'fixture'});
  apply({type:'task_snapshot',task:{id:'fixture',runtime_epoch:'epoch',history_generation:'g',title:'fixture',workspace:{id:'w',name:'w',path:'/tmp'},model:'fixture',status:'running',items:[],requests:[],updated_at_ms:0,cursor:'0'}});
  apply({type:'update',task_id:'fixture',cursor:'1',event:{type:'item',item:{id:'tail',kind:'assistant',status:'running',text:''}}});
  const times=[], started=performance.now();
  let maximumOutput=0;
  for(let index=2;index<=10001;index++){
    const start=performance.now();
    const result=apply({type:'update',task_id:'fixture',cursor:String(index),event:{type:'delta',item_id:'tail',text:'x'.repeat(32)}});
    times.push(performance.now()-start);
    maximumOutput=Math.max(maximumOutput,result.length);
  }
  const elapsed=performance.now()-started;
  times.sort((a,b)=>a-b);
  console.log(JSON.stringify({runtime:process.version,events:10000,delta_bytes:32,elapsed_ms:elapsed,p50_call_ms:times[5000],p95_call_ms:times[9500],maximum_output_bytes:maximumOutput,wasm_linear_memory_bytes:core.memory.buffer.byteLength,scope:'Local release WASM projection including JS encoding, copying and result decoding. Not device UI frame performance.'},null,2));
} finally { core.rove_client_close(handle); }
