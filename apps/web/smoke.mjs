import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";

// Explicit opt-in: this check controls an existing, real, read-only test task.
const origin = process.env.ROVE_WEB_ORIGIN;
const token = process.env.ROVE_WEB_TOKEN;
let taskId = process.env.ROVE_WEB_TASK;
assert(origin && token && taskId, "Set ROVE_WEB_ORIGIN, ROVE_WEB_TOKEN and ROVE_WEB_TASK for a real pwd/ls test task");
const directory = await mkdtemp(join(tmpdir(), "rove-workbench-chrome-"));
const pause = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const exceptions = [];
const sockets = [];
const messages = [];
let chrome;
async function until(action, description, timeout = 120000) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) { if (await action()) return; await pause(100); }
  throw new Error(`Timed out: ${description}`);
}
async function api(path, body) {
  const response = await fetch(origin + path, { method: body ? "POST" : "GET", headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" }, body: body ? JSON.stringify(body) : undefined });
  return { status: response.status, data: await response.json() };
}
async function page(cdpOrigin) {
  const target = await (await fetch(cdpOrigin + "/json/new?about:blank", { method: "PUT" })).json();
  const socket = new WebSocket(target.webSocketDebuggerUrl); sockets.push(socket);
  const pending = new Map(); let sequence = 0;
  socket.addEventListener("message", ({ data }) => {
    const message = JSON.parse(data);
    if (message.id) {
      const reply = pending.get(message.id); pending.delete(message.id);
      if (reply) message.error ? reply.reject(new Error(message.error.message)) : reply.resolve(message.result);
    }
    if (message.method === "Runtime.exceptionThrown") exceptions.push(message.params.exceptionDetails.text);
    if (message.method === "Network.requestWillBeSent" && message.params.request.url.endsWith("/messages")) messages.push(message.params.request);
  });
  await once(socket, "open");
  async function call(method, params = {}) {
    const id = ++sequence;
    const result = new Promise((resolve, reject) => pending.set(id, { resolve, reject }));
    socket.send(JSON.stringify({ id, method, params }));
    let timer;
    try { return await Promise.race([result, new Promise((_, reject) => { timer = setTimeout(() => reject(new Error(`CDP: ${method}`)), 5000); })]); }
    finally { clearTimeout(timer); pending.delete(id); }
  }
  async function evaluate(expression) {
    const result = await call("Runtime.evaluate", { expression, returnByValue: true, awaitPromise: true });
    if (result.exceptionDetails) throw new Error(result.exceptionDetails.text);
    return result.result.value;
  }
  await call("Runtime.enable");
  await call("Network.enable");
  await call("Page.navigate", { url: `${origin}/#task=${encodeURIComponent(taskId)}` });
  await until(() => evaluate("document.readyState === 'complete' && Boolean(document.getElementById('access-key'))"), "page load");
  await evaluate(`document.getElementById('access-key').value=${JSON.stringify(token)};document.getElementById('login-form').requestSubmit()`);
  await until(() => evaluate("state.connected"), "native task connected");
  if (taskId === "new") await evaluate("document.getElementById('new-task').click()");
  return { call, evaluate };
}
try {
  chrome = spawn(process.env.CHROME_BIN || "google-chrome", ["--headless=new", "--no-sandbox", "--disable-gpu", "--disable-dev-shm-usage", "--disable-background-timer-throttling", "--disable-renderer-backgrounding", "--no-first-run", "--no-default-browser-check", "--remote-debugging-port=0", `--user-data-dir=${directory}`, "about:blank"], { stdio: ["ignore", "ignore", "pipe"] });
  let output = "";
  chrome.stderr.on("data", (data) => { output += data; });
  await until(() => Boolean(output.match(/DevTools listening on ws:\/\/127\.0\.0\.1:(\d+)/)), "Chrome startup", 10000);
  const cdpOrigin = `http://127.0.0.1:${output.match(/DevTools listening on ws:\/\/127\.0\.0\.1:(\d+)/)[1]}`;
  const primary = await page(cdpOrigin);
  if (taskId === "new") {
    await primary.evaluate("const model=state.models.find(model => model.id === state.tasks.find(task => task.model)?.model) || state.models.find(model => model.default);if(model){document.getElementById('model').value=model.id;document.getElementById('model').dispatchEvent(new Event('change'));const effort=model.efforts.find(item => item.reasoningEffort === 'low') || model.efforts[0];if(effort)document.getElementById('effort').value=effort.reasoningEffort}");
    await primary.evaluate("document.getElementById('prompt').value='请使用原生工具运行 pwd 和 ls -la，然后用中文一句话介绍这个目录。不要修改文件。';document.getElementById('prompt').dispatchEvent(new Event('input'));document.getElementById('composer').requestSubmit()");
    await until(() => primary.evaluate("state.task?.requests.length > 0"), "new task receives native approval");
    taskId = await primary.evaluate("state.task.id");
    assert.equal(messages.length, 1);
    const original = JSON.parse(messages[0].postData);
    assert(original.model && original.effort, "explicit model and reasoning selection reaches the native turn");
    assert.equal((await api(`/v1/tasks/${taskId}`)).data.model, original.model);
    const retry = await api(`/v1/tasks/${taskId}/messages`, original);
    assert.equal(retry.data.status, "native_accepted");
    const conflict = await api(`/v1/tasks/${taskId}/messages`, { ...original, text: "changed" });
    assert.equal(conflict.status, 409);
    assert.equal((await api(`/v1/tasks/${taskId}`)).data.items.filter(item => item.kind === "user").length, 1);
  }
  const peer = await page(cdpOrigin);
  await primary.call("Emulation.setDeviceMetricsOverride", { width: 1440, height: 1000, deviceScaleFactor: 1, mobile: false });
  await primary.call("Page.bringToFront");
  assert.equal(await primary.evaluate("document.getElementById('login').hidden"), true);
  assert.equal(await primary.evaluate("document.getElementById('access-key').value"), "");
  const task = (await api(`/v1/tasks/${taskId}`)).data;
  assert(task.requests.length > 0, "start this check with real pwd/ls approval requests pending");
  const attention = (await api("/v1/workbench/attention")).data;
  assert(attention.some(request => request.task_id === taskId), "native requests appear in the unified inbox");
  await primary.evaluate("document.getElementById('open-attention').click()");
  await until(() => primary.evaluate("document.getElementById('attention-list').children.length > 0"), "attention inbox cards");
  await primary.evaluate("document.querySelector('[data-close=\"attention-dialog\"]').click()");
  const allowed = /^\/bin\/bash -lc (?:pwd|'(?:pwd && ls -la|ls -la)')$/;
  for (const request of task.requests) assert.match(request.command, allowed);
  const screenshot = async (name) => {
    const result = await primary.call("Page.captureScreenshot", { format: "png" });
    await writeFile(`.rove/${name}.png`, Buffer.from(result.data, "base64"));
  };
  await screenshot("web-approval-light");
  const firstDecision = await primary.evaluate("const entry=state.requests.values().next().value;entry.approve.click();entry.operation");
  const decisionRetry = await api(firstDecision.path, firstDecision.body);
  assert(["dispatching", "native_accepted", "native_resolved"].includes(decisionRetry.data.status));
  await primary.evaluate("for (const entry of state.requests.values()) entry.approve.click()");
  await until(async () => {
    const snapshot = (await api(`/v1/tasks/${taskId}`)).data;
    for (const request of snapshot.requests) assert.match(request.command, allowed);
    await primary.evaluate("for (const entry of state.requests.values()) if (entry.request.status === 'open' && !entry.busy) entry.approve.click()");
    return snapshot.requests.length === 0;
  }, "native approval acknowledgment");
  await until(async () => {
    const snapshot = (await api(`/v1/tasks/${taskId}`)).data;
    for (const request of snapshot.requests) assert.match(request.command, allowed);
    await primary.evaluate("for (const entry of state.requests.values()) if (entry.request.status === 'open' && !entry.busy) entry.approve.click()");
    return peer.evaluate("state.task.requests.length === 0");
  }, "peer sees native resolution");
  const operations = await primary.evaluate("Array.from(state.requests.values()).map(entry => entry.operation)");
  assert.deepEqual(operations, []);
  const savedDraft = "断线与任务切换测试草稿";
  await primary.evaluate(`document.getElementById('prompt').value=${JSON.stringify(savedDraft)};document.getElementById('prompt').dispatchEvent(new Event('input'));state.socket.close()`);
  await until(() => primary.evaluate("!state.connected"), "socket disconnect");
  await until(() => primary.evaluate("state.connected"), "bounded snapshot reconnect");
  assert.equal(await primary.evaluate("document.getElementById('prompt').value"), savedDraft);
  await until(async () => {
    const snapshot = (await api(`/v1/tasks/${taskId}`)).data;
    for (const request of snapshot.requests) assert.match(request.command, allowed);
    await primary.evaluate("for (const entry of state.requests.values()) if (entry.request.status === 'open' && !entry.busy) entry.approve.click()");
    return primary.evaluate("state.task.status === 'idle' && state.task.items.some(item => item.kind === 'assistant' && item.status === 'completed')");
  }, "real model response");
  assert(await primary.evaluate("state.task.items.some(item => item.kind === 'command' && item.exit_code === 0)"));
  await primary.evaluate("document.querySelector('.tool-card').open=true");
  await screenshot("web-result-light");
  await primary.evaluate("document.getElementById('theme-toggle').click()");
  await screenshot("web-result-dark");
  await primary.call("Emulation.setDeviceMetricsOverride", { width: 390, height: 844, deviceScaleFactor: 1, mobile: true });
  await primary.evaluate("new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)))");
  assert.equal(await primary.evaluate("document.documentElement.scrollWidth <= innerWidth"), true);
  assert.equal(await primary.evaluate("['send','theme-toggle','conversation','composer'].every(id => { const box=document.getElementById(id).getBoundingClientRect(); return box.x >= 0 && box.right <= innerWidth; })"), true);
  await screenshot("web-mobile-dark");
  assert.equal(await primary.evaluate("localStorage.length + sessionStorage.length"), 0);
  await primary.evaluate("document.getElementById('new-task').click()");
  await primary.evaluate(`selectTask(${JSON.stringify(taskId)})`);
  assert.equal(await primary.evaluate("document.getElementById('prompt').value"), savedDraft);
  await primary.evaluate("document.getElementById('prompt').value='请继续查看目录，说明其中的内容。';document.getElementById('prompt').dispatchEvent(new Event('input'));document.getElementById('composer').requestSubmit()");
  await until(() => primary.evaluate("!state.sending && state.task.status === 'running' && Boolean(state.task.turn_id)"), "next real turn accepted");
  const attempt = await primary.evaluate("state.task.items.filter(item => item.kind === 'user').length");
  await primary.evaluate("document.getElementById('interrupt').click()");
  await until(() => primary.evaluate("state.task.status === 'interrupted'"), "native turn interruption");
  assert.equal(await primary.evaluate("document.getElementById('send').disabled"), true);
  await primary.evaluate("document.getElementById('logout').click()");
  assert.equal(await primary.evaluate("state.token"), "");
  assert.equal(await primary.evaluate("document.getElementById('app-shell').inert"), true);
  assert.deepEqual(exceptions, []);
  console.log(JSON.stringify({ checks: ["native chat", "explicit model and reasoning selection", "same-ID retry", "real native approvals and unified inbox", "native command output and exit codes", "peer updates", "draft-preserving reconnect and switching", "light/dark screenshots", "390px controls visible", "native interrupt", "memory-only token", "no browser exceptions"], task_id: taskId, user_messages_at_interrupt: attempt }, null, 2));
} finally {
  for (const socket of sockets) socket.close();
  if (chrome?.pid && chrome.exitCode === null) { chrome.kill("SIGTERM"); await Promise.race([once(chrome, "exit"), pause(3000)]); if (chrome.exitCode === null && chrome.signalCode === null) { chrome.kill("SIGKILL"); await once(chrome, "exit"); } }
  await rm(directory, { recursive: true, force: true, maxRetries: 3, retryDelay: 100 });
}
