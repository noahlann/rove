import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { randomUUID } from "node:crypto";

const origin=process.env.ROVE_WEB_ORIGIN,token=process.env.ROVE_WEB_TOKEN;
assert(origin && token,"Set ROVE_WEB_ORIGIN and ROVE_WEB_TOKEN");
const profile=await mkdtemp(join(tmpdir(),"rove-features-browser-")),workspace=await mkdtemp(join(tmpdir(),"rove-features-workspace-"));
const sockets=[],exceptions=[],issues=[];let chrome,cdp,taskId,terminalId,workspaceId,forkId;
const pause=ms=>new Promise(resolve=>setTimeout(resolve,ms));
async function until(action,label,duration=30000){const end=Date.now()+duration;while(Date.now()<end){if(await action())return;await pause(100);}throw new Error(`Timeout: ${label}`);}
async function api(path,body){const response=await fetch(origin+path,{method:body?"POST":"GET",headers:{Authorization:`Bearer ${token}`,"Content-Type":"application/json"},body:body?JSON.stringify(body):undefined});return {status:response.status,data:await response.json()};}
async function page(){
  const target=await(await fetch(cdp+"/json/new?about:blank",{method:"PUT"})).json(),socket=new WebSocket(target.webSocketDebuggerUrl);sockets.push(socket);await once(socket,"open");
  let sequence=0;const pending=new Map();
  socket.onmessage=({data})=>{const message=JSON.parse(data);if(message.id){const reply=pending.get(message.id);pending.delete(message.id);if(reply)message.error?reply.reject(new Error(message.error.message)):reply.resolve(message.result);}if(message.method==="Runtime.exceptionThrown")exceptions.push(message.params.exceptionDetails);if(message.method==="Log.entryAdded" && message.params.entry.level==="error")issues.push(message.params.entry.text);};
  async function call(method,params={}){const id=++sequence,result=new Promise((resolve,reject)=>pending.set(id,{resolve,reject}));socket.send(JSON.stringify({id,method,params}));let timer;try{return await Promise.race([result,new Promise((_,reject)=>{timer=setTimeout(()=>reject(new Error(method)),15000);})]);}finally{clearTimeout(timer);pending.delete(id);}}
  async function evaluate(expression){const result=await call("Runtime.evaluate",{expression,returnByValue:true,awaitPromise:true});if(result.exceptionDetails)throw new Error(JSON.stringify(result.exceptionDetails));return result.result.value;}
  async function screenshot(name){const result=await call("Page.captureScreenshot",{format:"png"});await writeFile(`.rove/${name}.png`,Buffer.from(result.data,"base64"));}
  await call("Runtime.enable");await call("Log.enable");await call("Emulation.setDeviceMetricsOverride",{width:1440,height:1000,deviceScaleFactor:1,mobile:false});await call("Page.navigate",{url:`${origin}/#task=${taskId}`});
  await until(()=>evaluate("document.readyState==='complete' && Boolean(document.getElementById('access-key'))"),"page load");await evaluate(`$('access-key').value=${JSON.stringify(token)};$('login-form').requestSubmit()`);await until(()=>evaluate(`state.connected && state.task?.id===${JSON.stringify(taskId)}`),"login");
  return {call,evaluate,screenshot};
}
try{
  await writeFile(join(workspace,"result.txt"),"immutable result fixture\n");
  const registered=await api("/v1/workspaces",{name:"功能验收工作区",path:workspace});assert.equal(registered.status,200);
  workspaceId=(await api("/v1/workbench")).data.workspaces.find(item=>item.path===workspace).id;
  const created=await api("/v1/tasks",{command_id:randomUUID(),workspace_id:workspaceId});taskId=created.data.task_id;assert.equal(created.status,202);
  chrome=spawn(process.env.CHROME_BIN||"google-chrome",["--headless=new","--no-sandbox","--disable-gpu","--disable-dev-shm-usage","--disable-background-timer-throttling","--disable-renderer-backgrounding","--no-first-run","--remote-debugging-port=0",`--user-data-dir=${profile}`,"about:blank"],{stdio:["ignore","ignore","pipe"]});let output="";chrome.stderr.on("data",data=>{output+=data;});await until(()=>/DevTools listening on ws:\/\/127\.0\.0\.1:(\d+)/.test(output),"Chrome");cdp=`http://127.0.0.1:${output.match(/DevTools listening on ws:\/\/127\.0\.0\.1:(\d+)/)[1]}`;
  const root=await page();
  await root.evaluate("$('open-terminal').click();$('terminal-profile').value='shell';$('terminal-name').value='浏览器真实终端验收'");
  await until(()=>root.evaluate("$('terminal-profile').options.length===4"),"installed native profiles");
  await root.evaluate("$('terminal-profile').value='shell';$('terminal-create').requestSubmit()");await until(()=>root.evaluate("Boolean(terminalClient.epoch)"),"tmux snapshot");terminalId=await root.evaluate("terminalClient.id");
  await root.evaluate("acquireTerminal()");assert(await root.evaluate("Boolean(terminalClient.token)"));
  const nativeCommand="printf '\\033[32mROVE_BROWSER_TERMINAL_OK\\033[0m 你好\\n'\r";
  await root.evaluate(`inputTerminal(${JSON.stringify(nativeCommand)})`);
  const terminalText="Array.from({length:terminalClient.term.buffer.active.length},(_,i)=>terminalClient.term.buffer.active.getLine(i)?.translateToString(true)).join('\\n')";
  try { await until(()=>root.evaluate(`(${terminalText}).split('\\n').some(line=>line.trim()==='ROVE_BROWSER_TERMINAL_OK 你好')`),"real ANSI and UTF8 output"); } catch(error) { console.error(await root.evaluate(`({text:${terminalText},status:$('terminal-state').textContent})`));throw error; }
  await root.evaluate("$('terminal-fit').click()");await until(()=>root.evaluate("terminalClient.lease.size_version>0"),"fenced terminal resize");await root.screenshot("web-native-terminal");
  const first=await root.evaluate("({client_id:terminalClient.client,lease_token:terminalClient.token,generation:terminalClient.lease.generation})"),peer=await page();await peer.evaluate(`$('open-terminal').click();openTerminal(${JSON.stringify(terminalId)})`);await until(()=>peer.evaluate("Boolean(terminalClient.epoch)"),"second terminal observer");
  await peer.evaluate("acquireTerminal()");assert(await peer.evaluate("!terminalClient.token && $('terminal-state').textContent.includes('Another Rove client')"));await peer.evaluate("acquireTerminal(true)");await until(()=>root.evaluate("!terminalClient.token"),"takeover fences old page");
  assert.equal((await api(`/v1/terminals/${encodeURIComponent(terminalId)}/actions/input`,{...first,command_id:randomUUID(),data:Buffer.from("echo rejected\r").toString("base64")})).status,409);
  await peer.evaluate("$('terminal-dialog').close()");await until(()=>peer.evaluate("!terminalClient.ws"),"detach");assert((await api("/v1/terminals")).data.items.some(item=>item.id===terminalId));
  await root.call("Page.bringToFront");await root.evaluate("$('terminal-dialog').close()");try{await until(()=>root.evaluate("!terminalClient.ws"),"root detach");}catch(error){console.error(await root.evaluate("({open:$('terminal-dialog').open,ws:terminalClient.ws?.readyState,token:Boolean(terminalClient.token),status:$('terminal-state').textContent})"),exceptions);throw error;}await root.evaluate(`$('open-terminal').click();openTerminal(${JSON.stringify(terminalId)})`);await until(()=>root.evaluate(`Boolean(terminalClient.epoch) && (${terminalText}).includes('ROVE_BROWSER_TERMINAL_OK 你好')`),"reattach to native screen");
  await root.evaluate("$('terminal-dialog').close()");await until(()=>root.evaluate("!terminalClient.ws"),"terminal close");
  await root.evaluate("const transfer=new DataTransfer();transfer.items.add(new File(['ROVE_ATTACHMENT_NATIVE_OK\\n'],'rove-attachment.txt',{type:'text/plain'}));$('attachment-input').files=transfer.files;$('attachment-input').dispatchEvent(new Event('change'))");await until(()=>root.evaluate("selectedAttachments(state.selected).length===1 && !uploadBusy"),"chunked browser upload");
  const attachment=await root.evaluate("fileDrafts.get(state.selected)[0]");assert.equal(attachment.state,"ready");
  assert.equal((await fetch(`${origin}/v1/files/${attachment.id}/content`,{headers:{Authorization:`Bearer ${token}`}})).status,200);
  await root.evaluate("$('open-files').click()");await until(()=>root.evaluate("$('workspace-files').textContent.includes('result.txt')"),"workspace browsing");await root.evaluate("[...$('workspace-files').querySelectorAll('button')].find(button=>button.textContent.includes('result.txt')).click()");await until(()=>root.evaluate("!$('file-preview').hidden && $('file-preview').textContent==='immutable result fixture\\n'"),"immutable artifact preview");await root.screenshot("web-files-artifacts");await root.evaluate("$('files-dialog').close()");
  await root.evaluate("const model=state.models.find(item=>item.id===state.tasks.find(task=>task.model)?.model)||state.models.find(item=>item.default);if(model){$('model').value=model.id;renderEfforts();$('effort').value=model.efforts.find(item=>item.reasoningEffort==='low')?.reasoningEffort||'';}$('prompt').value='请仅用 cat 读取本轮附加的 rove-attachment.txt，并回复文件中的那一行文字。不要修改任何文件。';$('composer').requestSubmit()");
  await until(async()=>{
    const task=(await api(`/v1/tasks/${taskId}`)).data;
    for(const request of task.requests){assert.equal(request.kind,'command');assert(request.command.includes('cat') && request.command.includes('/artifacts/'),request.command);await root.evaluate("for(const entry of state.requests.values())if(entry.request.status==='open'&&!entry.busy)entry.approve.click()");}
    return task.status==='idle' && task.items.some(item=>item.kind==='assistant' && item.text.includes('ROVE_ATTACHMENT_NATIVE_OK'));
  },"model reads actual attachment",120000);
  const before=(await api(`/v1/tasks/${taskId}`)).data,turns=(await api(`/v1/tasks/${taskId}/turns`)).data;assert(turns.data.length>0);
  await root.evaluate("$('open-timeline').click()");await until(()=>root.evaluate("$('timeline-list').children.length>0"),"native timeline");await root.screenshot("web-native-history-actions");await root.evaluate("$('fork-task').click()");await until(()=>root.evaluate(`!state.sending && state.selected!==${JSON.stringify(taskId)} && Boolean(state.task)`),"native fork");forkId=await root.evaluate("state.selected");assert.notEqual(forkId,taskId);
  await root.evaluate(`selectTask(${JSON.stringify(taskId)})`);await root.evaluate("$('open-timeline').click()");await until(()=>root.evaluate("$('timeline-list').children.length>0"),"revert timeline");await root.evaluate("$('timeline-list').querySelector('button').click();$('revert-understood').checked=true;$('revert-understood').dispatchEvent(new Event('change'));$('revert-submit').click()");await until(()=>root.evaluate(`!state.sending && !$('timeline-dialog').open && state.task.runtime_epoch!==${JSON.stringify(before.runtime_epoch)}`),"native revert");
  assert.equal((await api(`/v1/tasks/${taskId}/messages`,{command_id:randomUUID(),runtime_epoch:before.runtime_epoch,history_generation:before.history_generation,text:"stale"})).status,409);
  assert.equal((await api(`/v1/tasks/${taskId}/turns`)).data.data.length,0);
  await root.evaluate("$('open-settings').click()");await until(()=>root.evaluate("$('settings-state').textContent==='设置已加载。'"),"settings");await root.evaluate("showAudit.click()");await until(()=>root.evaluate("auditList.children.length>0"),"persisted audit");assert.equal((await api('/v1/diagnostics')).data.storage.schema,7);
  await root.call("Emulation.setDeviceMetricsOverride",{width:390,height:844,deviceScaleFactor:1,mobile:true});await root.screenshot("web-feature-settings-narrow");assert(await root.evaluate("document.documentElement.scrollWidth<=innerWidth"));
  assert.deepEqual(exceptions,[]);assert(!issues.some(issue=>/Content Security Policy|Refused to/.test(issue)),JSON.stringify(issues));
  console.log(JSON.stringify({checks:["installed CLI profiles","native tmux UTF8 and ANSI","input lease takeover","stale lease rejection","versioned resize","detach and reattach","chunked browser attachment","immutable workspace export and preview","native model reads attachment","native history fork and revert","old generation rejected","audit and diagnostics","390px settings","no JS or CSP errors"],task_id:taskId,fork_id:forkId,terminal_id:terminalId},null,2));
}finally{
  for(const socket of sockets)socket.close();if(chrome){chrome.kill('SIGTERM');await Promise.race([once(chrome,'exit'),pause(5000)]);if(chrome.exitCode===null)chrome.kill('SIGKILL');}
  if(terminalId){const lease=await api(`/v1/terminals/${encodeURIComponent(terminalId)}/lease`,{client_id:'cleanup',take_over:true});if(lease.status===200)await api(`/v1/terminals/${encodeURIComponent(terminalId)}/actions/close`,{client_id:'cleanup',lease_token:lease.data.token,generation:lease.data.lease.generation,command_id:randomUUID()});}
  for(const id of [forkId,taskId].filter(Boolean)){const task=(await api(`/v1/tasks/${id}`)).data;if(['idle','failed','interrupted'].includes(task.status))await api(`/v1/tasks/${id}/manage/archive`,{command_id:randomUUID(),runtime_epoch:task.runtime_epoch});}
  if(workspaceId)await api('/v1/workspaces',{name:'',path:workspace,remove:true});await rm(profile,{recursive:true,force:true});await rm(workspace,{recursive:true,force:true});
}
