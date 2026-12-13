import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
const origin=process.env.ROVE_WEB_ORIGIN,token=process.env.ROVE_WEB_TOKEN;
assert(origin && token,"Set ROVE_WEB_ORIGIN and ROVE_WEB_TOKEN");
async function api(path,body){const response=await fetch(origin+path,{method:body?"POST":"GET",headers:{Authorization:`Bearer ${token}`,"Content-Type":"application/json"},body:body?JSON.stringify(body):undefined});return {status:response.status,data:await response.json()};}
const launch={command_id:randomUUID(),workspace_id:'playground',profile:'shell',name:'Bounded input journal fixture'},terminal=await api('/v1/terminals',launch);assert.equal(terminal.status,200,JSON.stringify(terminal));
const id=terminal.data.id,path=`/v1/terminals/${encodeURIComponent(id)}`;let lease;
try{
  assert.equal((await api('/v1/terminals',launch)).data.id,id,'launch retry must reuse the original native pane');
  assert.equal((await api('/v1/terminals',{...launch,name:'changed'})).status,409);
  const acquired=await api(path+'/lease',{client_id:'terminal-soak'});assert.equal(acquired.status,200);lease=acquired.data;
  const scope={client_id:'terminal-soak',lease_token:lease.token,generation:lease.lease.generation},epoch=lease.lease.epoch;
  let renewed=Date.now(),first,last;const samples=[],start=performance.now();
  for(let sequence=1;sequence<=600;sequence++){
    if(Date.now()-renewed>10000){assert.equal((await api(path+'/actions/renew',scope)).status,200);renewed=Date.now();}
    const input={...scope,command_id:`t-${epoch}-${scope.generation}-${sequence}`,sequence,data:Buffer.from('#').toString('base64')};if(sequence===1)first=input;last=input;
    const before=performance.now(),result=await api(path+'/actions/input',input);samples.push(performance.now()-before);
    assert.equal(result.status,200,JSON.stringify(result));assert.equal(result.data.status,'native_accepted',JSON.stringify(result));
  }
  assert.equal((await api(path+'/actions/input',last)).data.status,'native_accepted');
  assert.equal((await api(path+'/actions/input',first)).status,409,'retired input must not execute a second time');
  const gap={...last,sequence:602,command_id:`t-${epoch}-${scope.generation}-602`};assert.equal((await api(path+'/actions/input',gap)).status,409);
  samples.sort((a,b)=>a-b);
  console.log(JSON.stringify({checks:['600 actual native input deliveries','bounded journal survives original 512-command cap','recent same-ID receipt','retired sequence rejected','skipped sequence rejected'],samples:600,elapsed_ms:Number((performance.now()-start).toFixed(3)),http_delivery_p50_ms:Number(samples[299].toFixed(3)),http_delivery_p95_ms:Number(samples[569].toFixed(3)),http_delivery_p99_ms:Number(samples[593].toFixed(3)),terminal_id:id},null,2));
}finally{
  if(lease)await api(path+'/actions/close',{client_id:'terminal-soak',lease_token:lease.token,generation:lease.lease.generation,command_id:randomUUID()});
}
assert.equal((await api('/v1/terminals',launch)).data.id,id);
assert(!(await api('/v1/terminals')).data.items.some(item=>item.id===id),'retry of a closed launch must not start a replacement');
