import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";

// Read-only browser verification: no prompts, approvals, resumes or interrupts.
const origin = process.env.ROVE_WEB_ORIGIN;
const token = process.env.ROVE_WEB_TOKEN;
const existing = process.env.ROVE_WEB_EXISTING;
const historical = process.env.ROVE_WEB_HISTORY;
assert(origin && token && existing && historical, "Set ROVE_WEB_ORIGIN, ROVE_WEB_TOKEN, ROVE_WEB_EXISTING and ROVE_WEB_HISTORY");
const profile = await mkdtemp(join(tmpdir(), "rove-shared-review-"));
const pause = ms => new Promise(resolve => setTimeout(resolve, ms));
const exceptions = [];
let chrome, socket;
async function until(action, label) {
  const deadline = Date.now() + 30000;
  while (Date.now() < deadline) { if (await action()) return; await pause(100); }
  throw new Error(`Timed out: ${label}`);
}
try {
  chrome = spawn(process.env.CHROME_BIN || "google-chrome", ["--headless=new", "--no-sandbox", "--disable-gpu", "--disable-dev-shm-usage", "--no-first-run", "--remote-debugging-port=0", `--user-data-dir=${profile}`, "about:blank"], { stdio: ["ignore", "ignore", "pipe"] });
  let output = "";
  chrome.stderr.on("data", data => { output += data; });
  await until(() => /DevTools listening on ws:\/\/127\.0\.0\.1:(\d+)/.test(output), "Chrome startup");
  const port = output.match(/DevTools listening on ws:\/\/127\.0\.0\.1:(\d+)/)[1];
  const target = await (await fetch(`http://127.0.0.1:${port}/json/new?about:blank`, { method: "PUT" })).json();
  socket = new WebSocket(target.webSocketDebuggerUrl);
  await once(socket, "open");
  const pending = new Map(); let sequence = 0;
  socket.onmessage = ({ data }) => {
    const message = JSON.parse(data);
    if (message.id) {
      const reply = pending.get(message.id); pending.delete(message.id);
      if (reply) message.error ? reply.reject(new Error(message.error.message)) : reply.resolve(message.result);
    }
    if (message.method === "Runtime.exceptionThrown") exceptions.push(message.params.exceptionDetails.text);
  };
  async function call(method, params = {}) {
    const id = ++sequence;
    const result = new Promise((resolve, reject) => pending.set(id, { resolve, reject }));
    socket.send(JSON.stringify({ id, method, params }));
    let timer;
    try { return await Promise.race([result, new Promise((_, reject) => { timer = setTimeout(() => reject(new Error(method)), 5000); })]); }
    finally { clearTimeout(timer); pending.delete(id); }
  }
  async function evaluate(expression) {
    const result = await call("Runtime.evaluate", { expression, returnByValue: true, awaitPromise: true });
    if (result.exceptionDetails) throw new Error(result.exceptionDetails.text);
    return result.result.value;
  }
  async function screenshot(name) {
    const result = await call("Page.captureScreenshot", { format: "png" });
    await writeFile(`.rove/${name}.png`, Buffer.from(result.data, "base64"));
  }
  await call("Runtime.enable");
  await call("Emulation.setDeviceMetricsOverride", { width: 1440, height: 1000, deviceScaleFactor: 1, mobile: false });
  await call("Page.navigate", { url: `${origin}/#task=${encodeURIComponent(existing)}` });
  await until(() => evaluate("document.readyState === 'complete' && Boolean(document.getElementById('access-key'))"), "page load");
  await evaluate(`document.getElementById('access-key').value=${JSON.stringify(token)};document.getElementById('login-form').requestSubmit()`);
  await until(() => evaluate(`state.connected && state.task?.id === ${JSON.stringify(existing)}`), "existing native thread");
  assert.equal(await evaluate("state.mode === 'shared_codex' && state.task.origin === 'existing' && state.capabilities.live_attach"), true);
  assert.equal(await evaluate("Boolean(state.task.turn_id) && state.task.items.length > 0"), true);
  assert.equal(await evaluate("state.task.error === null && document.getElementById('error-banner').hidden"), true);
  const controlsVisible = "['send','composer','theme-toggle'].every(id => { const box=document.getElementById(id).getBoundingClientRect(); return box.x >= 0 && box.right <= innerWidth && box.y >= 0 && box.bottom <= innerHeight; })";
  assert.equal(await evaluate(controlsVisible), true, "desktop composer stays inside the viewport with many sessions");
  await screenshot("web-existing-session");
  if (await evaluate("!document.getElementById('earlier-messages').hidden")) {
    await evaluate("document.getElementById('earlier-messages').click()");
    await until(() => evaluate("document.getElementById('history-dialog').open && document.getElementById('history-messages').children.length > 0"), "older item page");
    assert.equal(await evaluate("document.getElementById('history-messages').children.length > 0"), true);
    await evaluate("document.getElementById('close-history').click()");
  }
  await evaluate("document.getElementById('past-tasks').click()");
  await until(() => evaluate("!state.historyBusy && state.historyTasks.length > 0"), "history list");
  await evaluate(`selectTask(${JSON.stringify(historical)})`);
  assert.equal(await evaluate("state.task.status === 'offline' && !document.getElementById('resume-task').hidden && document.getElementById('send').disabled"), true);
  await screenshot("web-history-session");
  await call("Emulation.setDeviceMetricsOverride", { width: 390, height: 844, deviceScaleFactor: 1, mobile: true });
  await evaluate("new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)))");
  assert.equal(await evaluate("document.documentElement.scrollWidth <= innerWidth"), true);
  assert.equal(await evaluate(controlsVisible), true, "mobile composer stays inside the viewport");
  await screenshot("web-shared-mobile");
  const deepLink = await evaluate("state.historyTasks.find(task => !state.tasks.some(current => current.id === task.id))?.id");
  assert(deepLink, "an unloaded native history is available for cold-link verification");
  await call("Page.navigate", { url: `${origin}/?entry=deep-link#task=${encodeURIComponent(deepLink)}` });
  await until(() => evaluate(`document.readyState === 'complete' && location.search === '?entry=deep-link' && Boolean(document.getElementById('login')) && !document.getElementById('login').hidden`), "cold history link login");
  await evaluate(`document.getElementById('access-key').value=${JSON.stringify(token)};document.getElementById('login-form').requestSubmit()`);
  try {
    await until(() => evaluate(`state.connected && state.task?.id === ${JSON.stringify(deepLink)}`), "cold link opens the requested native history");
  } catch (error) {
    throw new Error(`${error.message}: ${JSON.stringify(await evaluate("({hash:location.hash,selected:state.selected,connected:state.connected,loginError:document.getElementById('login-error').textContent,error:document.getElementById('error-message').textContent})"))}`);
  }
  assert.equal(await evaluate("state.task.status === 'offline' && document.getElementById('send').disabled"), true);
  assert.deepEqual(exceptions, []);
  console.log(JSON.stringify({ origin, existing_thread: existing, checks: ["same native execution", "public output", "older page dialog", "native history list", "history remains offline", "resume explicit", "390px layout", "cold history deep link", "no browser exceptions"] }, null, 2));
} finally {
  socket?.close();
  if (chrome?.pid && chrome.exitCode === null) {
    chrome.kill("SIGTERM"); await Promise.race([once(chrome, "exit"), pause(3000)]);
    if (chrome.exitCode === null && chrome.signalCode === null) { chrome.kill("SIGKILL"); await once(chrome, "exit"); }
  }
  await rm(profile, { recursive: true, force: true, maxRetries: 3, retryDelay: 100 });
}
