import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { randomUUID } from 'node:crypto';

const origin = process.env.ROVE_WEB_ORIGIN, token = process.env.ROVE_WEB_TOKEN;
assert(origin && token, 'Set ROVE_WEB_ORIGIN and ROVE_WEB_TOKEN');
const profile = await mkdtemp(join(tmpdir(), 'rove-flutter-browser-'));
const workspace = await mkdtemp(join(tmpdir(), 'rove-flutter-fixture-'));
let chrome, socket, call, evaluate, taskId, workspaceId, terminalId, ownsTask = false;
const exceptions = [], errors = [], checks = [], media = [];
const semanticText = "(document.body.textContent+' '+[...document.querySelectorAll('[aria-label]')].map(node=>node.getAttribute('aria-label')).join(' '))";
const pause = ms => new Promise(resolve => setTimeout(resolve, ms));
async function until(action, label, duration = 45000) { const end = Date.now() + duration; while (Date.now() < end) { if (await action()) return; await pause(150); } throw new Error(`Timeout: ${label}`); }
async function api(path, body) { const response = await fetch(origin + path, {method: body ? 'POST' : 'GET', headers: {Authorization: `Bearer ${token}`, 'Content-Type':'application/json'}, body: body ? JSON.stringify(body) : undefined}); const data = await response.json(); assert(response.ok, JSON.stringify(data)); return data; }
async function click(label) {
  let point;
  await until(async()=>point=await evaluate(`(() => {const nodes=[...document.querySelectorAll('[role="button"],button,[role="tab"],[role="menuitem"],[role="option"]')].filter(n=>n.getBoundingClientRect().width>0);const text=n=>(n.getAttribute('aria-label')||n.textContent).trim();const label=${JSON.stringify(label)};const node=nodes.find(n=>text(n)===label)||nodes.find(n=>text(n).startsWith(label+'\\n'))||nodes.find(n=>text(n).includes(label));if(!node)return null;const r=node.getBoundingClientRect();return {x:r.x+r.width/2,y:r.y+r.height/2}})()`),`button: ${label}`,5000);
  assert(point, `Missing button: ${label}`);
  await call('Input.dispatchMouseEvent', {type:'mousePressed',button:'left',clickCount:1,...point});
  await call('Input.dispatchMouseEvent', {type:'mouseReleased',button:'left',clickCount:1,...point});
  await pause(350);
}
async function fill(index, text) {
  let point;
  await until(async()=>point=await evaluate(`(() => {const nodes=[...document.querySelectorAll('flt-semantics input,flt-semantics textarea')].filter(n=>n.getBoundingClientRect().width>0);const node=${typeof index === 'string' ? `nodes.find(n=>(n.getAttribute('aria-label')||'').includes(${JSON.stringify(index)}))` : `nodes.at(${index})`};if(!node)return null;const r=node.getBoundingClientRect();return {x:r.x+r.width/2,y:r.y+r.height/2}})()`),`input: ${index}`,5000);
  assert(point, `Missing input: ${index}`);
  await call('Input.dispatchMouseEvent', {type:'mousePressed',button:'left',clickCount:1,...point});
  await call('Input.dispatchMouseEvent', {type:'mouseReleased',button:'left',clickCount:1,...point});
  await pause(200);
  await call('Input.dispatchKeyEvent', {type:'keyDown',key:'a',code:'KeyA',modifiers:2,windowsVirtualKeyCode:65});
  await call('Input.dispatchKeyEvent', {type:'keyUp',key:'a',code:'KeyA',modifiers:2,windowsVirtualKeyCode:65});
  await call('Input.insertText', {text});
  await pause(150);
  assert.equal(await evaluate('document.activeElement.value'), text, `Input did not reach the focused Flutter editor: ${index}`);
}
async function revealTool(label) {
  for (let attempt=0;attempt<24;attempt++) {
    const point=await evaluate(`(() => {const label=${JSON.stringify(label)};const node=[...document.querySelectorAll('[role="button"],button')].find(n=>{const text=(n.getAttribute('aria-label')||n.textContent).trim();return (text===label||text.startsWith(label+'\\n'))&&n.getBoundingClientRect().width>0});if(!node)return null;const r=node.getBoundingClientRect();return {y:r.y+r.height/2}})()`);
    if(point&&point.y>140&&point.y<700) {
      await call('Input.dispatchMouseEvent',{type:'mouseWheel',x:1000,y:400,deltaX:0,deltaY:point.y-220});
      await pause(400);return;
    }
    await call('Input.dispatchMouseEvent',{type:'mouseWheel',x:1000,y:400,deltaX:0,deltaY:point?Math.max(-500,Math.min(500,point.y-400)):-400});
    await pause(300);
  }
  throw new Error(`Tool is not visible: ${label}`);
}
try {
  await until(async()=>{try{return (await fetch(origin+'/health')).ok}catch{return false}},'backend');
  if (process.env.ROVE_CLIENT_EXISTING_ID) {
    assert(process.env.ROVE_CLIENT_READ_ONLY, 'Existing sessions require read-only mode');
    taskId = process.env.ROVE_CLIENT_EXISTING_ID;
  } else {
    await writeFile(join(workspace, 'fixture.js'), 'export const enabled = false;\n');
    await api('/v1/workspaces', {name:'Flutter 验收夹具',path:workspace});
    workspaceId = (await api('/v1/workbench')).workspaces.find(item=>item.path===workspace).id;
    taskId = (await api('/v1/tasks', {command_id:randomUUID(),workspace_id:workspaceId})).task_id;
    ownsTask = true;
  }
  let current = await api(`/v1/tasks/${taskId}`);
  const title = ownsTask ? `Flutter 客户端验收 ${taskId.slice(-6)}` : current.title;
  if (ownsTask) await api(`/v1/tasks/${taskId}/manage/rename`, {command_id:randomUUID(),runtime_epoch:current.runtime_epoch,text:title});
  chrome = spawn(process.env.CHROME_BIN || 'google-chrome', ['--headless=new','--no-sandbox','--enable-unsafe-swiftshader','--use-angle=swiftshader','--disable-dev-shm-usage','--disable-background-timer-throttling','--no-first-run','--remote-debugging-port=0',`--user-data-dir=${profile}`,'about:blank'], {stdio:['ignore','ignore','pipe']});
  let output=''; chrome.stderr.on('data', data=>output+=data);
  await until(()=>/DevTools listening on ws:\/\/127\.0\.0\.1:(\d+)/.test(output),'Chrome');
  const cdp=`http://127.0.0.1:${output.match(/DevTools listening on ws:\/\/127\.0\.0\.1:(\d+)/)[1]}`;
  const target=await (await fetch(cdp+'/json/new?about:blank',{method:'PUT'})).json();
  socket=new WebSocket(target.webSocketDebuggerUrl); await once(socket,'open');
  let serial=0; const pending=new Map();
  socket.onmessage=({data})=>{const m=JSON.parse(data);if(m.id){const p=pending.get(m.id);pending.delete(m.id);if(p)m.error?p.reject(new Error(m.error.message)):p.resolve(m.result)}if(m.method==='Runtime.exceptionThrown')exceptions.push(m.params.exceptionDetails);if(m.method==='Log.entryAdded'&&m.params.entry.level==='error')errors.push(`${m.params.entry.text} ${m.params.entry.url||''}`);if(m.method==='Network.responseReceived'&&m.params.response.url.includes('/media?'))media.push(m.params.response);if(m.method==='Fetch.requestPaused'){const safe=m.params.request.method!=='POST'||m.params.request.url.startsWith(`${origin}/v1/tasks/${taskId}/`);if(!safe)errors.push('Test blocked a command outside its dedicated thread');call(safe?'Fetch.continueRequest':'Fetch.failRequest',{requestId:m.params.requestId,...(!safe?{errorReason:'Aborted'}:{})}).catch(()=>{})}};
  call=async(method,params={})=>{const id=++serial;const result=new Promise((resolve,reject)=>pending.set(id,{resolve,reject}));socket.send(JSON.stringify({id,method,params}));let timer;try{return await Promise.race([result,new Promise((_,reject)=>timer=setTimeout(()=>reject(new Error(method)),20000))])}finally{clearTimeout(timer);pending.delete(id)}};
  evaluate=async(expression)=>{const result=await call('Runtime.evaluate',{expression,returnByValue:true,awaitPromise:true});if(result.exceptionDetails)throw new Error(JSON.stringify(result.exceptionDetails));return result.result.value};
  await call('Runtime.enable'); await call('Log.enable');
  await call('Network.enable');
  await call('Fetch.enable',{patterns:[{urlPattern:origin+'/v1/tasks/*',requestStage:'Request'}]});
  await call('Emulation.setDeviceMetricsOverride',{width:1280,height:1000,deviceScaleFactor:1,mobile:false});
  await call('Page.navigate',{url:origin+'/client/'});
  await until(()=>evaluate("Boolean(document.querySelector('flt-semantics-placeholder'))"),'Flutter bootstrap');
  await evaluate("document.querySelector('flt-semantics-placeholder').click()");
  await until(()=>evaluate(`${semanticText}.includes('连接工作台')`),'semantics');
  const visual = process.env.ROVE_CLIENT_VISUAL;
  assert(!visual || process.env.ROVE_CLIENT_READ_ONLY, 'Visual capture requires read-only mode');
  async function capture(name) {
    await pause(500);
    await writeFile(`.rove/flutter-harmony-${name}.png`,Buffer.from((await call('Page.captureScreenshot',{format:'png'})).data,'base64'));
  }
  async function viewport(width, height) {
    await call('Emulation.setDeviceMetricsOverride',{width,height,deviceScaleFactor:1,mobile:width<600});
    await pause(500);
  }
  if (visual) {
    await capture('connection-desktop');
    await viewport(390,844); await capture('connection-mobile');
    await viewport(1280,1000);
  }
  await fill(1, token);
  await click('连接工作台');
  await until(()=>evaluate(`${semanticText}.includes(${JSON.stringify(title)})`),'real task list');
  await until(()=>evaluate(`!${semanticText}.includes('正在连接电脑')`),'overview fresh');
  checks.push('compiled Flutter login and native session list');
  if (visual) {
    await capture('sessions-desktop');
    await viewport(390,844); await capture('sessions-mobile');
    await click('机器'); await capture('machine-mobile');
    await click('设置与诊断'); await capture('settings-mobile'); await click('Back');
    if (await evaluate(`${semanticText}.includes('工作区与设备')`)) {
      await click('工作区与设备'); await capture('devices-mobile'); await click('Back');
    }
    await click('通知'); await capture('notifications-mobile');
    await click('会话');
    await click('切换主题'); await capture('sessions-dark'); await click('切换主题');
    await viewport(1280,1000);
  }
  // Locate through the real search UI; lazy session cards can be offscreen.
  await fill('搜索会话', title);
  await click(title);
  await until(()=>evaluate(`${semanticText}.includes(${JSON.stringify(title)})&&${semanticText}.includes('已同步')`),'dedicated live task');
  if (visual) {
    await capture('chat-desktop');
    await viewport(390,844); await capture('chat-mobile');
    await click('文件与产物'); await capture('files-mobile'); await click('Back');
    if (await evaluate(`${semanticText}.includes('模型与推理设置')`)) {
      await click('模型与推理设置'); await capture('model-sheet'); await click('完成');
    }
    await viewport(1280,1000);
    checks.push('real Flutter connection, sessions, machine, dark theme and chat at 390/1280 px');
  }
  if (process.env.ROVE_CLIENT_VISUAL_DIFF) {
    assert(process.env.ROVE_CLIENT_READ_ONLY, 'Diff-only inspection requires read-only mode');
    await revealTool('文件修改'); await click('文件修改');
    await capture('diff-accessibility');
    checks.push('read-only native diff inspection captured for visual review');
  }
  if (!process.env.ROVE_CLIENT_READ_ONLY) {
    await fill('发送给 Codex', '只回复两行 Markdown：第一行 **Flutter 已连接**，第二行 `42`。不要运行工具，不修改文件。');
    await click('发送');
    await until(async()=>{current=await api(`/v1/tasks/${taskId}`);return current.status==='idle'&&current.items.some(item=>item.kind==='assistant'&&item.text.includes('Flutter 已连接'))},'native reply',180000);
    await until(()=>evaluate(`${semanticText}.includes('Flutter 已连接')`),'reply rendering');
    checks.push('Flutter composer to original Codex and streamed Markdown reply');
    if (process.env.ROVE_CLIENT_EXTENDED) {
      async function settled(label) {
        await until(async()=>{
          current=await api(`/v1/tasks/${taskId}`);
          for (const request of current.requests) {
            assert(['command','file'].includes(request.kind),JSON.stringify(request));
            await click('仅批准本次').catch(()=>{});
          }
          return ['idle','failed','interrupted'].includes(current.status);
        },label,180000);
        assert.equal(current.status,'idle',JSON.stringify(current.error));
      }
      await fill('发送给 Codex', '图前：识别图片。');
      const png = await evaluate("(async()=>{const canvas=document.createElement('canvas');canvas.width=64;canvas.height=64;const ctx=canvas.getContext('2d');ctx.fillStyle='red';ctx.fillRect(0,0,64,64);const blob=await new Promise(resolve=>canvas.toBlob(resolve,'image/png'));const transfer=new DataTransfer();transfer.items.add(new File([blob],'red.png',{type:'image/png'}));document.dispatchEvent(new ClipboardEvent('paste',{clipboardData:transfer,bubbles:true,cancelable:true}));return canvas.toDataURL('image/png').split(',')[1]})()");
      await writeFile(join(workspace,'red.png'),Buffer.from(png,'base64'));
      await until(()=>evaluate(`${semanticText}.includes('red.png')&&!${semanticText}.includes('取消上传')`),'paste image upload');
      await fill('发送给 Codex','图后：不要运行工具，只回复 RED 或其他实际颜色。');
      await click('发送');
      await until(async()=>{current=await api(`/v1/tasks/${taskId}`);return current.items.some(item=>item.kind==='user'&&item.content?.some(part=>part.type==='image'))},'ordered image accepted');
      await settled('native vision');
      assert(current.items.filter(item=>item.kind==='assistant').at(-1).text.match(/RED|红/i));
      assert.deepEqual(current.items.filter(item=>item.kind==='user').at(-1).content.map(part=>part.type),['text','image','text']);
      checks.push('pasted image in ordered text/image/text and native vision');
      await click('沿用模式'); await click('Plan 规划');
      await fill('发送给 Codex','只规划如何把 fixture.js 中 enabled 改为 true。不要运行工具或修改文件，无需提问。'); await click('发送');
      await until(async()=>{current=await api(`/v1/tasks/${taskId}`);return current.collaboration_mode==='plan'},'Plan accepted'); await settled('Plan reply');
      assert.equal(await readFile(join(workspace,'fixture.js'),'utf8'),'export const enabled = false;\n');
      await click('Plan 规划'); await click('执行');
      await fill('发送给 Codex',"现在使用 apply_patch 将 fixture.js 中 enabled 改为 true，运行 node --input-type=module -e 'console.log(42)'。回复一个表格和 JavaScript 代码块，并用 ![结果](red.png) 展示工作区的 red.png。"); await click('发送');
      await until(async()=>{current=await api(`/v1/tasks/${taskId}`);return current.collaboration_mode==='default'},'execution accepted'); await settled('native file edit');
      assert((await readFile(join(workspace,'fixture.js'),'utf8')).includes('true'));
      assert(current.items.some(item=>item.changes?.some(change=>change.diff.includes('true'))));
      await revealTool('文件修改'); await click('文件修改');
      // Canvas text and Web expansion flags require visual review of this capture.
      await writeFile('.rove/flutter-client-diff.png',Buffer.from((await call('Page.captureScreenshot',{format:'png'})).data,'base64'));
      await call('Input.dispatchMouseEvent',{type:'mouseWheel',x:1000,y:650,deltaX:0,deltaY:2000});
      await pause(500);
      await until(()=>media.some(response=>response.status===200),'authenticated reply image');
      await pause(500);
      await writeFile('.rove/flutter-client-reply.png',Buffer.from((await call('Page.captureScreenshot',{format:'png'})).data,'base64'));
      checks.push('native Plan/default switch, real file diff, shell and reply image');
      await click('Goal'); await fill('目标','不要执行工具或修改文件。只回复目标已完成并将本目标标记为完成。'); await fill('Token 预算','1000'); await click('保存并启用');
      await until(async()=>{current=await api(`/v1/tasks/${taskId}`);return current.goal?.tokenBudget===1000},'native Goal');
      await click('Goal'); await click('暂停'); await until(async()=>{current=await api(`/v1/tasks/${taskId}`);return current.goal?.status==='paused'},'Goal pause');
      await click('Goal'); await click('清除'); await until(async()=>{current=await api(`/v1/tasks/${taskId}`);return !current.goal},'Goal clear');
      checks.push('native Goal objective, budget, pause and clear from Flutter');
    }
  }
  if (process.env.ROVE_CLIENT_TERMINAL) {
    const before = new Set((await api('/v1/terminals')).items.map(item=>item.id));
    await click('Back'); await click('机器'); await click('原生终端');
    await click('启动终端');
    const roots = (await api('/v1/workbench')).workspaces;
    if (roots[0].id !== workspaceId) {await click(roots[0].name);await click('Flutter 验收夹具');}
    await click('启动');
    await until(async()=>{const created=(await api('/v1/terminals')).items.filter(item=>!before.has(item.id));assert(created.length<=1);terminalId=created[0]?.id;return terminalId},'dedicated terminal');
    await until(()=>evaluate(`${semanticText}.includes('已接回原生画面')`),'native terminal snapshot');
    await click('取得输入控制');
    const observer = new WebSocket(`${origin.replace(/^http/,'ws')}/v1/terminals/${encodeURIComponent(terminalId)}/events`);
    let output='';
    observer.onmessage=({data})=>{const frame=JSON.parse(data);if(frame.data)output=(output+Buffer.from(frame.data,'base64').toString()).slice(-8192)};
    await once(observer,'open');observer.send(JSON.stringify({type:'authenticate',token}));
    try {
      await click('文字输入');
      await fill('终端文本',"printf '\\033[32m%s%s\\033[0m\\n' ROVE_ CLIENT_TERMINAL_OK");
      await click('输入文字');await click('Enter');
      await until(()=>output.includes('ROVE_CLIENT_TERMINAL_OK'),'Flutter terminal input and ANSI output');
      await click('同步尺寸');await click('释放');await click('重新连接');
      await until(()=>evaluate(`${semanticText}.includes('已接回原生画面')`),'terminal reconnect');
      await click('取得输入控制');
      await writeFile('.rove/flutter-client-terminal.png',Buffer.from((await call('Page.captureScreenshot',{format:'png'})).data,'base64'));
      await click('结束终端');await click('结束终端');
      await until(()=>evaluate(`${semanticText}.includes('此终端已结束')`),'owned terminal close');
      checks.push('Flutter terminal create, lease, ANSI command output, resize, release, reconnect and close');
    } finally {observer.close();}
  }
  await call('Emulation.setDeviceMetricsOverride',{width:390,height:844,deviceScaleFactor:1,mobile:true});
  await pause(600);
  assert(await evaluate('document.documentElement.scrollWidth<=innerWidth+1'));
  await writeFile('.rove/flutter-client.png',Buffer.from((await call('Page.captureScreenshot',{format:'png'})).data,'base64'));
  assert.equal(exceptions.length,0,JSON.stringify(exceptions));
  assert(!errors.some(error=>/Content Security Policy|Refused to/.test(error)),JSON.stringify(errors));
  console.log(JSON.stringify({checks,native_thread:taskId,exceptions:exceptions.length,errors},null,2));
} catch(error) {
  if(call) await writeFile('.rove/flutter-client-failure.png',Buffer.from((await call('Page.captureScreenshot',{format:'png'})).data,'base64')).catch(()=>{});
  console.error('Semantics:',evaluate?await evaluate(`${semanticText}.slice(0,16000)`).catch(()=>null):null);
  console.error('Browser errors:',errors,exceptions);
  console.error('Expansion semantics:',evaluate?await evaluate("[...document.querySelectorAll('[aria-expanded]')].map(node=>({state:node.getAttribute('aria-expanded'),label:node.getAttribute('aria-label'),text:node.textContent,children:[...node.querySelectorAll('[aria-label]')].map(part=>part.getAttribute('aria-label'))}))").catch(()=>null):null);
  throw error;
} finally {
  socket?.close(); if(chrome){chrome.kill('SIGTERM');await Promise.race([once(chrome,'exit'),pause(3000)]);if(chrome.exitCode===null)chrome.kill('SIGKILL')}
  if(terminalId){const client_id=`fixture-${randomUUID()}`;try{const lease=await api(`/v1/terminals/${encodeURIComponent(terminalId)}/lease`,{client_id,take_over:true});await api(`/v1/terminals/${encodeURIComponent(terminalId)}/actions/close`,{command_id:randomUUID(),client_id,lease_token:lease.token,generation:lease.lease.generation})}catch{}await api(`/v1/terminals/${encodeURIComponent(terminalId)}/forget`,{}).catch(()=>{})}
  if(taskId&&ownsTask){let current=await api(`/v1/tasks/${taskId}`);if(current.goal)await api(`/v1/tasks/${taskId}/manage/goal-clear`,{command_id:randomUUID(),runtime_epoch:current.runtime_epoch});if(['running','starting'].includes(current.status)&&current.turn_id){await api(`/v1/tasks/${taskId}/interrupt`,{command_id:randomUUID(),runtime_epoch:current.runtime_epoch,turn_id:current.turn_id});await until(async()=>!['running','starting'].includes((await api(`/v1/tasks/${taskId}`)).status),'cleanup interrupt').catch(()=>{})}current=await api(`/v1/tasks/${taskId}`);if(!['running','starting'].includes(current.status))await api(`/v1/tasks/${taskId}/manage/archive`,{command_id:randomUUID(),runtime_epoch:current.runtime_epoch})}
  if(workspaceId)await api('/v1/workspaces',{name:'',path:workspace,remove:true});
  await rm(profile,{recursive:true,force:true});
  await rm(workspace,{recursive:true,force:true});
}
