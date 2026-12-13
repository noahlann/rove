import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";

// Use only an idle, dedicated test thread. This check renames, resumes and finally archives it.
const origin = process.env.ROVE_WEB_ORIGIN, token = process.env.ROVE_WEB_TOKEN, taskId = process.env.ROVE_WEB_TASK;
assert(origin && token && taskId && taskId !== "new", "Set origin, token and a dedicated native test thread ID");
const directory = await mkdtemp(join(tmpdir(), "rove-management-chrome-"));
const workspace = await mkdtemp(join(tmpdir(), "rove-management-workspace-"));
const sockets = [], exceptions = [], operations = [];
const pause = ms => new Promise(resolve => setTimeout(resolve, ms));
let chrome, cdpOrigin, deviceId;
async function until(action, label, duration = 30000) {
  const deadline = Date.now() + duration;
  while (Date.now() < deadline) { if (await action()) return; await pause(100); }
  throw new Error(`Timed out: ${label}`);
}
async function api(path, body, credential = token) {
  const response = await fetch(origin + path, { method: body ? "POST" : "GET", headers: { Authorization: `Bearer ${credential}`, "Content-Type": "application/json" }, body: body ? JSON.stringify(body) : undefined });
  return { status: response.status, data: await response.json() };
}
async function page(login = true) {
  const target = await (await fetch(cdpOrigin + "/json/new?about:blank", { method: "PUT" })).json();
  const socket = new WebSocket(target.webSocketDebuggerUrl); sockets.push(socket);
  const pending = new Map(); let serial = 0;
  socket.onmessage = ({ data }) => {
    const message = JSON.parse(data);
    if (message.id) { const reply = pending.get(message.id); pending.delete(message.id); if (reply) message.error ? reply.reject(new Error(message.error.message)) : reply.resolve(message.result); }
    if (message.method === "Runtime.exceptionThrown") exceptions.push(message.params.exceptionDetails.text);
    if (message.method === "Network.requestWillBeSent" && /\/manage\//.test(message.params.request.url)) operations.push(message.params.request);
  };
  await once(socket, "open");
  async function call(method, params = {}) {
    const id = ++serial, result = new Promise((resolve, reject) => pending.set(id, { resolve, reject }));
    socket.send(JSON.stringify({ id, method, params }));
    let timer;
    try { return await Promise.race([result, new Promise((_, reject) => { timer = setTimeout(() => reject(new Error(method)), 10000); })]); }
    finally { clearTimeout(timer); pending.delete(id); }
  }
  async function evaluate(expression) {
    const result = await call("Runtime.evaluate", { expression, returnByValue: true, awaitPromise: true });
    if (result.exceptionDetails) throw new Error(JSON.stringify(result.exceptionDetails));
    return result.result.value;
  }
  async function screenshot(name) { const result = await call("Page.captureScreenshot", { format: "png" }); await writeFile(`.rove/${name}.png`, Buffer.from(result.data, "base64")); }
  await call("Runtime.enable"); await call("Network.enable");
  await call("Emulation.setDeviceMetricsOverride", { width: 1440, height: 1000, deviceScaleFactor: 1, mobile: false });
  await call("Page.navigate", { url: `${origin}/#task=${encodeURIComponent(taskId)}` });
  await until(() => evaluate("document.readyState === 'complete' && Boolean(document.getElementById('access-key'))"), "page load");
  if (login) {
    await evaluate(`$('access-key').value=${JSON.stringify(token)};$('login-form').requestSubmit()`);
    await until(() => evaluate(`state.connected && state.task?.id === ${JSON.stringify(taskId)}`), "administrator login");
  }
  return { call, evaluate, screenshot };
}
try {
  const before = (await api(`/v1/tasks/${taskId}`)).data;
  assert(["idle", "failed", "interrupted"].includes(before.status), "test thread must have no active turn");
  assert.equal(before.requests.length, 0);
  chrome = spawn(process.env.CHROME_BIN || "google-chrome", ["--headless=new", "--no-sandbox", "--disable-gpu", "--disable-dev-shm-usage", "--disable-background-timer-throttling", "--disable-renderer-backgrounding", "--no-first-run", "--remote-debugging-port=0", `--user-data-dir=${directory}`, "about:blank"], { stdio: ["ignore", "ignore", "pipe"] });
  let output = ""; chrome.stderr.on("data", data => { output += data; });
  await until(() => /DevTools listening on ws:\/\/127\.0\.0\.1:(\d+)/.test(output), "Chrome startup");
  cdpOrigin = `http://127.0.0.1:${output.match(/DevTools listening on ws:\/\/127\.0\.0\.1:(\d+)/)[1]}`;
  const root = await page();
  assert(await root.evaluate("state.models.length > 0 && $('model').options.length > 1"));
  await root.evaluate("$('open-settings').click()");
  await until(() => root.evaluate("$('settings-state').textContent === '设置已加载。'"), "settings");
  await root.screenshot("web-management-settings");
  await root.evaluate(`$('workspace-name').value='验收工作区';$('workspace-directory').value=${JSON.stringify(workspace)};$('workspace-form').requestSubmit()`);
  await until(() => root.evaluate(`state.workspaces.some(item => item.path === ${JSON.stringify(workspace)})`), "registered workspace");
  await root.evaluate("$('notify-finished').checked=false;$('notification-preferences').requestSubmit()");
  await until(() => root.evaluate("state.preferences.notify_finished === false"), "saved preference");
  await root.evaluate("$('ticket-scope').value='read';$('ticket-form').requestSubmit()");
  await until(() => root.evaluate("Boolean($('issued-ticket').value)"), "pairing ticket");
  const ticket = await root.evaluate("$('issued-ticket').value");
  const reader = await page(false);
  await reader.evaluate(`$('pair-name').value='验收只读浏览器';$('pair-ticket').value=${JSON.stringify(ticket)};$('pair-form').requestSubmit()`);
  await until(() => reader.evaluate("state.connected && state.identity.scope === 'read'"), "read device pairing");
  deviceId = await reader.evaluate("state.identity.id");
  assert.equal(await reader.evaluate("state.preferences.notify_finished"), false, "saved preferences loaded at login");
  assert.equal(await reader.evaluate("$('send').disabled && $('new-task').disabled && $('model').disabled"), true);
  const readerToken = await reader.evaluate("state.token");
  assert.equal((await api("/v1/tasks", {}, readerToken)).status, 403);
  assert.equal((await api("/v1/devices", undefined, readerToken)).status, 403);
  assert.equal((await api("/v1/pairing/exchange", { ticket, name: "Replay" }, "")).status, 410);
  await root.evaluate("loadSettings()");
  await root.evaluate("[...$('device-list').children].find(row => row.textContent.includes('验收只读浏览器')).querySelector('button').click()");
  await until(() => reader.evaluate("!$('login').hidden && state.token === ''"), "revocation disconnects the open page");
  assert.equal((await api("/v1/identity", undefined, readerToken)).status, 401);
  assert.equal(await root.evaluate("state.connected"), true);
  await root.evaluate("$('issued-ticket').value='';$('ticket-scope').value='control';$('ticket-form').requestSubmit()");
  await until(() => root.evaluate("Boolean($('issued-ticket').value)"), "control pairing ticket");
  const controlTicket = await root.evaluate("$('issued-ticket').value");
  await reader.evaluate(`$('pair-name').value='验收控制浏览器';$('pair-ticket').value=${JSON.stringify(controlTicket)};$('pair-form').requestSubmit()`);
  await until(() => reader.evaluate("state.connected && state.identity.scope === 'control'"), "control device pairing");
  deviceId = await reader.evaluate("state.identity.id");
  const controlToken = await reader.evaluate("state.token");
  assert.equal((await api("/v1/devices", undefined, controlToken)).status, 403);
  await reader.evaluate("$('open-session').click();$('session-name').value='Rove 控制设备验收';$('rename-form').requestSubmit()");
  await until(() => root.evaluate("state.task?.title === 'Rove 控制设备验收'"), "control device changes native metadata");
  await root.evaluate(`$('notify-finished').checked=true;$('notification-preferences').requestSubmit();document.querySelector('[data-close="settings-dialog"]').click()`);
  await until(() => root.evaluate("state.preferences.notify_finished"), "restore preference");
  await root.evaluate("$('open-attention').click()");
  await until(() => root.evaluate("!$('attention-state').textContent.includes('正在')"), "attention inbox");
  await root.evaluate("document.querySelector('[data-close=\"attention-dialog\"]').click();$('open-notifications').click()");
  await until(() => root.evaluate(`state.notifications.some(item => item.task_id === ${JSON.stringify(taskId)})`), "durable task notifications");
  const noticeId = await root.evaluate(`state.notifications.find(item => item.task_id === ${JSON.stringify(taskId)}).id`);
  await root.evaluate(`$('notification-list').children[state.notifications.findIndex(item => item.id === ${JSON.stringify(noticeId)})].click()`);
  await until(() => root.evaluate("!$('notifications-dialog').open && state.connected"), "notification opens current state");
  assert((await api("/v1/notifications")).data.items.find(item => item.id === noticeId).read_at_ms);
  await root.evaluate("$('open-session').click();$('session-name').value='Rove 管理验收';$('rename-form').requestSubmit()");
  await until(() => root.evaluate("!state.sending && state.task?.title === 'Rove 管理验收' && !$('session-dialog').open"), "native rename");
  const rename = JSON.parse(operations.find(operation => operation.url.endsWith("/rename") && JSON.parse(operation.postData).text === "Rove 管理验收").postData);
  assert.equal((await api(`/v1/tasks/${taskId}/manage/rename`, rename)).data.status, "native_accepted");
  assert.equal((await api(`/v1/tasks/${taskId}/manage/rename`, { ...rename, text: "changed" })).status, 409);
  assert.equal((await api(`/v1/commands/${rename.command_id}`)).data.status, "native_accepted");
  await root.evaluate("$('live-query').value='Rove 管理验收';$('live-query').dispatchEvent(new Event('input'))");
  assert.equal(await root.evaluate("$('task-list').querySelectorAll('.task-row').length"), 1);
  await root.evaluate("$('live-query').value='';$('live-query').dispatchEvent(new Event('input'));$('open-session').click();$('archive-task').click()");
  await until(() => root.evaluate("!state.sending && state.selected === null && !$('session-dialog').open"), "archive returns to new task");
  const archive = JSON.parse(operations.find(operation => operation.url.endsWith("/archive")).postData);
  assert.equal((await api(`/v1/tasks/${taskId}/manage/archive`, archive)).data.status, "native_accepted");
  assert(!(await api("/v1/workbench")).data.tasks.some(task => task.id === taskId), "archive retry does not rehydrate an archived projection");
  await root.evaluate("$('archived-tasks').click()");
  await until(() => root.evaluate(`!state.historyBusy && state.historyTasks.some(item => item.id === ${JSON.stringify(taskId)})`), "archived native history");
  await root.evaluate(`selectTask(${JSON.stringify(taskId)}, true)`);
  assert.equal(await root.evaluate("state.task.status === 'offline' && $('send').disabled && $('resume-task').hidden && !$('unarchive-task').hidden"), true);
  assert.equal(await root.evaluate("new URLSearchParams(location.hash.slice(1)).get('archived')"), "1");
  await root.screenshot("web-management-archived");
  await root.evaluate("$('unarchive-task').click()");
  await until(() => root.evaluate("!state.sending && !state.archiveView && state.task?.status === 'offline'"), "unarchive without execution");
  const offlineEpoch = await root.evaluate("state.task.runtime_epoch");
  assert.equal(await root.evaluate("$('send').disabled && !$('resume-task').hidden"), true);
  await root.evaluate("$('resume-task').click()");
  await until(() => root.evaluate("!state.sending && state.task?.status === 'idle'"), "explicit resume");
  assert.notEqual(await root.evaluate("state.task.runtime_epoch"), offlineEpoch);
  assert.equal((await api(`/v1/tasks/${taskId}/messages`, { command_id: crypto.randomUUID(), runtime_epoch: offlineEpoch, text: "stale" })).status, 409);
  await root.evaluate("$('live-tasks').click();newTask()");
  await until(() => root.evaluate("state.connected && !state.task && state.socket.readyState === WebSocket.OPEN"), "overview remains subscribed");
  const current = (await api(`/v1/tasks/${taskId}`)).data;
  await api(`/v1/tasks/${taskId}/manage/rename`, { command_id: crypto.randomUUID(), runtime_epoch: current.runtime_epoch, text: "Rove 概览订阅验收" });
  await until(() => root.evaluate(`state.tasks.some(item => item.id === ${JSON.stringify(taskId)} && item.title === 'Rove 概览订阅验收')`), "summary updates while composing a new task");
  await root.call("Emulation.setDeviceMetricsOverride", { width: 390, height: 844, deviceScaleFactor: 1, mobile: true });
  await root.evaluate("$('menu-toggle').click();$('open-settings').click()");
  await until(() => root.evaluate("$('settings-state').textContent === '设置已加载。'"), "narrow settings");
  assert.equal(await root.evaluate("document.documentElement.scrollWidth <= innerWidth && $('settings-dialog').getBoundingClientRect().right <= innerWidth"), true);
  await root.screenshot("web-management-narrow");
  assert.equal(await root.evaluate("localStorage.length + sessionStorage.length"), 0);
  assert.deepEqual(exceptions, []);
  console.log(JSON.stringify({ task_id: taskId, checks: ["native model catalog", "workspace registration", "persistent preferences at login", "single-use pairing", "read-only enforcement", "revocation closes existing page", "control device native rename with no admin access", "attention inbox", "durable notifications and current-state open", "native rename and command retry", "current filter", "archive history and idempotent retry", "unarchive remains offline", "explicit resume and epoch fence", "overview live summaries", "390px settings", "no browser exceptions"] }, null, 2));
} finally {
  if (deviceId) await api(`/v1/devices/${deviceId}/revoke`, {}).catch(() => {});
  await api("/v1/workspaces", { name: "", path: workspace, remove: true }).catch(() => {});
  await api("/v1/settings", { notify_waiting: true, notify_finished: true }).catch(() => {});
  // Only the explicitly supplied test thread is cleaned up.
  const task = await api(`/v1/tasks/${taskId}`).catch(() => null);
  if (task?.status === 200 && !task.data.requests.length && ["idle", "failed", "interrupted", "offline"].includes(task.data.status)) await api(`/v1/tasks/${taskId}/manage/archive`, { command_id: crypto.randomUUID(), runtime_epoch: task.data.runtime_epoch }).catch(() => {});
  for (const socket of sockets) socket.close();
  if (chrome?.pid && chrome.exitCode === null) { chrome.kill("SIGTERM"); await Promise.race([once(chrome, "exit"), pause(3000)]); if (chrome.exitCode === null && chrome.signalCode === null) { chrome.kill("SIGKILL"); await once(chrome, "exit"); } }
  await rm(directory, { recursive: true, force: true, maxRetries: 3, retryDelay: 100 });
  await rm(workspace, { recursive: true, force: true });
}
