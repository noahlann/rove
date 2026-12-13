import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { randomUUID } from "node:crypto";
import { deflateSync } from "node:zlib";

const origin = process.env.ROVE_WEB_ORIGIN, token = process.env.ROVE_WEB_TOKEN;
assert(origin && token, "Set ROVE_WEB_ORIGIN and ROVE_WEB_TOKEN");
const workspace = await mkdtemp(join(tmpdir(), "rove-conversation-workspace-")), profile = await mkdtemp(join(tmpdir(), "rove-conversation-browser-"));
let chrome, socket, taskId, workspaceId, evaluate, call;
const exceptions = [], issues = [], checks = [];
const pause = ms => new Promise(resolve => setTimeout(resolve, ms));
async function until(action, label, duration = 30000) { const end = Date.now() + duration; while (Date.now() < end) { if (await action()) return; await pause(150); } throw new Error(`Timeout: ${label}`); }
async function api(path, body) { const response = await fetch(origin + path, { method: body ? "POST" : "GET", headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" }, body: body ? JSON.stringify(body) : undefined }); return { status: response.status, data: await response.json() }; }
async function task() { const response = await api(`/v1/tasks/${taskId}`); assert.equal(response.status, 200, JSON.stringify(response.data)); return response.data; }
function png() {
  const chunk = (name, data) => { const type = Buffer.from(name), crcData = Buffer.concat([type, data]); let crc = 0xffffffff; for (const byte of crcData) { crc ^= byte; for (let bit = 0; bit < 8; bit++) crc = crc >>> 1 ^ (crc & 1 ? 0xedb88320 : 0); } const head = Buffer.alloc(4), tail = Buffer.alloc(4); head.writeUInt32BE(data.length); tail.writeUInt32BE((crc ^ 0xffffffff) >>> 0); return Buffer.concat([head, type, data, tail]); };
  const header = Buffer.alloc(13); header.writeUInt32BE(64); header.writeUInt32BE(64, 4); header[8] = 8; header[9] = 2;
  const rows = Buffer.alloc(64 * (1 + 64 * 3)); for (let row = 0; row < 64; row++) for (let col = 0; col < 64; col++) rows[row * 193 + 1 + col * 3] = 255;
  return Buffer.concat([Buffer.from("89504e470d0a1a0a", "hex"), chunk("IHDR", header), chunk("IDAT", deflateSync(rows)), chunk("IEND", Buffer.alloc(0))]);
}
async function settled(label) {
  await until(async () => {
    const current = await task();
    if (current.error) console.error("Native diagnostic:", current.error);
    for (const request of current.requests) {
      assert(["command", "file"].includes(request.kind), JSON.stringify(request));
      await evaluate("for (const entry of state.requests.values()) if (entry.request.status === 'open' && !entry.busy) entry.approve.click()");
    }
    return ["idle", "failed", "interrupted"].includes(current.status) && current.items.some(item => item.kind === "assistant" && item.status === "completed");
  }, label, 180000);
  const current = await task(); assert.equal(current.status, "idle", JSON.stringify(current.error)); return current;
}
async function send(text, mode) {
  await evaluate(`$('collaboration-mode').value=${JSON.stringify(mode)};$('prompt').value=${JSON.stringify(text)};$('prompt').dispatchEvent(new Event('input'));$('composer').requestSubmit()`);
  await until(() => evaluate("!state.sending && !$('prompt').value"), "message accepted");
}
try {
  await until(async () => { try { return (await fetch(origin + "/health")).ok; } catch { return false; } }, "backend startup");
  const red = png(); await writeFile(join(workspace, "red.png"), red); await writeFile(join(workspace, "fixture.js"), "export const enabled = false;\n");
  assert.equal((await api("/v1/workspaces", { name: "聊天能力验收", path: workspace })).status, 200);
  workspaceId = (await api("/v1/workbench")).data.workspaces.find(item => item.path === workspace).id;
  const created = await api("/v1/tasks", { command_id: randomUUID(), workspace_id: workspaceId }); assert.equal(created.status, 202); taskId = created.data.task_id;
  chrome = spawn(process.env.CHROME_BIN || "google-chrome", ["--headless=new", "--no-sandbox", "--disable-gpu", "--disable-dev-shm-usage", "--disable-background-timer-throttling", "--disable-renderer-backgrounding", "--no-first-run", "--remote-debugging-port=0", `--user-data-dir=${profile}`, "about:blank"], { stdio: ["ignore", "ignore", "pipe"] });
  let output = ""; chrome.stderr.on("data", data => { output += data; }); await until(() => /DevTools listening on ws:\/\/127\.0\.0\.1:(\d+)/.test(output), "Chrome");
  const cdp = `http://127.0.0.1:${output.match(/DevTools listening on ws:\/\/127\.0\.0\.1:(\d+)/)[1]}`, target = await (await fetch(cdp + "/json/new?about:blank", { method: "PUT" })).json();
  socket = new WebSocket(target.webSocketDebuggerUrl); await once(socket, "open"); let sequence = 0; const pending = new Map();
  socket.onmessage = ({ data }) => { const message = JSON.parse(data); if (message.id) { const reply = pending.get(message.id); pending.delete(message.id); if (reply) message.error ? reply.reject(new Error(message.error.message)) : reply.resolve(message.result); } if (message.method === "Runtime.exceptionThrown") exceptions.push(message.params.exceptionDetails); if (message.method === "Log.entryAdded" && message.params.entry.level === "error") issues.push(message.params.entry.text); };
  call = async (method, params = {}) => { const id = ++sequence, result = new Promise((resolve, reject) => pending.set(id, { resolve, reject })); socket.send(JSON.stringify({ id, method, params })); let timer; try { return await Promise.race([result, new Promise((_, reject) => { timer = setTimeout(() => reject(new Error(method)), 20000); })]); } finally { clearTimeout(timer); pending.delete(id); } };
  evaluate = async expression => { const result = await call("Runtime.evaluate", { expression, returnByValue: true, awaitPromise: true }); if (result.exceptionDetails) throw new Error(JSON.stringify(result.exceptionDetails)); return result.result.value; };
  await call("Runtime.enable"); await call("Log.enable"); await call("Emulation.setDeviceMetricsOverride", { width: 1440, height: 1100, deviceScaleFactor: 1, mobile: false }); await call("Page.navigate", { url: `${origin}/#task=${taskId}` });
  await until(() => evaluate("document.readyState === 'complete' && Boolean(document.getElementById('access-key'))"), "page"); await evaluate(`$('access-key').value=${JSON.stringify(token)};$('login-form').requestSubmit()`); await until(() => evaluate(`state.connected && state.task?.id===${JSON.stringify(taskId)}`), "login");
  console.log("Connected dedicated native thread", taskId);
  const markdown = "# Heading\n\n**bold**, *italic*, ~~gone~~ and `inline`.\n\n> Quote\n\n- [x] Done\n- [ ] Next\n\n| A | B |\n| - | - |\n| 1 | 2 |\n\n```javascript\nconst answer = 42;\n```\n\n```diff\n-old\n+new\n```\n\n<script>globalThis.ROVE_XSS=1</script>\n\n[bad](javascript:alert(1))\n\n![red](red.png)";
  assert(await evaluate(`(()=>{const box=make('div');box.id='render-fixture';document.body.append(box);renderMarkdown(box,${JSON.stringify(markdown)});return Boolean(box.querySelector('h1') && box.querySelector('table') && box.querySelector('blockquote') && box.querySelector('input:disabled:checked') && box.querySelector('.hljs-keyword') && box.querySelector('.diff-add') && !box.querySelector('script') && !box.querySelector('a[href^="javascript:"]') && !globalThis.ROVE_XSS)})()`));
  await evaluate("for (const job of imageJobs.values()) job.visible=true;pumpImages()");
  await until(() => evaluate("document.querySelector('#render-fixture img')?.naturalWidth===64"), "authenticated Markdown image"); await evaluate("releaseMedia($('render-fixture'));$('render-fixture').remove()"); checks.push("GFM, tables, tasks, syntax, diff, XSS and authenticated image"); console.log(checks.at(-1));
  const invalid = await fetch(`${origin}/v1/tasks/${taskId}/media?${new URLSearchParams({ path: "/etc/passwd" })}`, { headers: { Authorization: `Bearer ${token}` } }); assert.equal(invalid.status, 400);
  const traversal = await fetch(`${origin}/v1/tasks/${taskId}/media?${new URLSearchParams({ path: "../red.png" })}`, { headers: { Authorization: `Bearer ${token}` } }); assert.equal(traversal.status, 400); checks.push("image path authorization and traversal rejection");
  await evaluate(`$('prompt').value='beforeafter';$('prompt').setSelectionRange(6,6);uploadAttachments([new File([Uint8Array.from(atob(${JSON.stringify(red.toString("base64"))}),c=>c.charCodeAt(0))],'inline.png',{type:'image/png'})])`);
  await until(() => evaluate("!uploadBusy && selectedAttachments(state.selected).length===1"), "middle insertion");
  assert.deepEqual(await evaluate("orderedInput(state.selected).map(part=>part.type==='text'?part.text:part.type)"), ["before", "image", "after"]);
  await evaluate("state.socket.close()"); await until(() => evaluate("!state.connected"), "draft disconnect"); await until(() => evaluate("state.connected"), "draft reconnect");
  assert.deepEqual(await evaluate("orderedInput(state.selected).map(part=>part.type==='text'?part.text:part.type)"), ["before", "image", "after"]);
  await evaluate("$('attachment-list').querySelector('button').click()"); await until(() => evaluate("selectedAttachments(state.selected).length===0 && !$('input-parts').children.length"), "image removal"); assert.equal(await evaluate("$('prompt').value"), "beforeafter"); checks.push("caret insertion, reconnect draft and lossless image removal");
  assert(await evaluate("(async()=>{uploadBusy=true;let blocked=false;try{await selectTask('different-thread')}catch{blocked=true}finally{uploadBusy=false;controls()}return blocked})()")); checks.push("upload navigation fence");
  if (!process.env.ROVE_CONVERSATION_CLIENT_ONLY) {
  await evaluate(`$('prompt').value='请识别下面这张图片的主色。图片之后是输出要求。';$('prompt').setSelectionRange($('prompt').value.length,$('prompt').value.length);uploadAttachments([new File([Uint8Array.from(atob(${JSON.stringify(red.toString("base64"))}),c=>c.charCodeAt(0))],'red.png',{type:'image/png'})])`);
  await until(() => evaluate("!uploadBusy && selectedAttachments(state.selected).length===1"), "inline image upload");
  assert.deepEqual(await evaluate("orderedInput(state.selected).map(part=>part.type)"), ["text", "image"]);
  await send("只回复 RED 或其他实际颜色名称。不要使用工具。", "default"); const imageReply = await settled("native image recognition");
  assert(imageReply.items.some(item => item.kind === "assistant" && /RED|红/i.test(item.text)), JSON.stringify(imageReply.items));
  const user = imageReply.items.find(item => item.kind === "user"); assert.deepEqual(user.content.map(part => part.type), ["text", "image", "text"]); checks.push("real native vision with ordered text/image/text");
  await send("请规划如何将 fixture.js 中 enabled 从 false 改为 true。只给出简短方案，不执行工具，不修改文件，无需提问。", "plan"); const planned = await settled("native Plan mode"); assert.equal(planned.collaboration_mode, "plan"); assert.equal(await readFile(join(workspace, "fixture.js"), "utf8"), "export const enabled = false;\n"); checks.push("native Plan mode and unchanged fixture");
  await send("现在执行：使用 apply_patch 把 fixture.js 中 enabled 改为 true。运行 node --input-type=module -e 'console.log(42)'。回复一个 Markdown 表格、一个 JavaScript 代码块，并用 ![结果](red.png) 显示工作区中的 red.png。", "default"); const executed = await settled("native changes and images");
  assert.equal(executed.collaboration_mode, "default"); assert((await readFile(join(workspace, "fixture.js"), "utf8")).includes("true")); assert(executed.items.some(item => item.changes?.some(change => change.diff.includes("true"))));
  await until(() => evaluate("Boolean($('messages').querySelector('.file-diff .diff-add') && $('messages').querySelector('.tool-command .hljs'))"), "real diff and command rendering");
  await until(() => evaluate("[...$('messages').querySelectorAll('.message.assistant img')].some(image=>image.naturalWidth===64)"), "actual reply image"); checks.push("native file diff, commands, Markdown and reply image");
  await evaluate("$('open-goal').click();$('goal-objective').value='不修改文件，不执行工具，仅回复 Goal 已完成，然后把此 Goal 标记为完成。';$('goal-budget').value='2000';$('goal-form').requestSubmit()");
  await until(() => evaluate("!state.sending && $('goal-operation').textContent.includes('已接收')"), "native goal set");
  const goal = (await task()).goal; assert(goal && goal.objective.includes("Goal"));
  await evaluate("$('goal-pause').click()"); await until(() => evaluate("!state.sending && state.task.goal?.status==='paused'"), "native goal pause");
  await evaluate("state.socket.close()"); await until(() => evaluate("!state.connected"), "goal disconnect"); await until(() => evaluate("state.connected && state.task.goal?.status==='paused' && state.task.goal.tokenBudget===2000"), "native goal recovery");
  await evaluate("$('goal-complete').click()"); await until(() => evaluate("!state.sending && state.task.goal?.status==='complete'"), "native goal complete");
  await evaluate("$('goal-clear').click()"); await until(() => evaluate("!state.sending && !state.task.goal"), "native goal clear"); await evaluate("$('goal-dialog').close()"); checks.push("native goal set, budget, pause, complete and clear");
  await writeFile(".rove/web-conversation-rich.png", Buffer.from((await call("Page.captureScreenshot", { format: "png" })).data, "base64"));
  await evaluate("for(const node of state.nodes.values())if(node.item.kind==='file' && node.item.changes?.some(change=>change.path.endsWith('fixture.js'))){node.root.open=true;node.root.scrollIntoView({block:'start'});break}");
  await writeFile(".rove/web-conversation-diff.png", Buffer.from((await call("Page.captureScreenshot", { format: "png" })).data, "base64"));
  }
  assert.deepEqual(exceptions, []); assert(!issues.some(issue => /Content Security Policy|Refused to/.test(issue)), JSON.stringify(issues));
  console.log(JSON.stringify({ checks, native_thread: taskId, errors: exceptions.length }, null, 2));
} catch (error) { if (evaluate) console.error("Browser state:", await evaluate("({error:$('error-message').textContent,goal:$('goal-operation').textContent,status:state.task?.status,reply:state.task?.items.filter(item=>item.kind==='assistant').at(-1)?.text,images:[...imageJobs].map(([node,job])=>({connected:node.isConnected,source:job.source,visible:job.visible,started:job.started,caption:job.caption.textContent,width:job.image.naturalWidth})),scroll:{top:$('conversation').scrollTop,height:$('conversation').scrollHeight,visible:$('conversation').clientHeight}})").catch(() => null)); console.error("Checks completed:", checks, "Browser exceptions:", exceptions); if(call)await writeFile('.rove/web-conversation-failure.png',Buffer.from((await call('Page.captureScreenshot',{format:'png'})).data,'base64')); throw error; }
finally {
  socket?.close(); if (chrome) { chrome.kill("SIGTERM"); await Promise.race([once(chrome, "exit"), pause(5000)]); if (chrome.exitCode === null) chrome.kill("SIGKILL"); }
  if (taskId) { let current = await task(); if (current.goal) await api(`/v1/tasks/${taskId}/manage/goal-clear`, { command_id: randomUUID(), runtime_epoch: current.runtime_epoch }); if (["running", "starting"].includes(current.status) && current.turn_id) { await api(`/v1/tasks/${taskId}/interrupt`, { command_id: randomUUID(), runtime_epoch: current.runtime_epoch, turn_id: current.turn_id }); await until(async () => !["running", "starting"].includes((await task()).status), "cleanup interrupt").catch(() => {}); } current = await task(); if (["idle", "failed", "interrupted"].includes(current.status)) await api(`/v1/tasks/${taskId}/manage/archive`, { command_id: randomUUID(), runtime_epoch: current.runtime_epoch }); }
  if (workspaceId) await api("/v1/workspaces", { name: "", path: workspace, remove: true }); await rm(profile, { recursive: true, force: true }); await rm(workspace, { recursive: true, force: true });
}
