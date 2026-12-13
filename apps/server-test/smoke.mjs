import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { mkdtemp, rm } from "node:fs/promises";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("../../", import.meta.url));
const token = "rove-browser-fixture-token";
const directory = await mkdtemp(join(tmpdir(), "rove-web-smoke-"));
const children = [];
const connections = [];
const exceptions = [];
const sentSubscriptions = [];
const pause = (ms) => new Promise((done) => setTimeout(done, ms));

async function port() {
  const server = createServer();
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  const number = server.address().port;
  await new Promise((done) => server.close(done));
  return number;
}

async function until(action, description, timeout = 10000) {
  const deadline = Date.now() + timeout;
  let latest;
  while (Date.now() < deadline) {
    try { const result = await action(); if (result) return result; } catch (error) { latest = error; }
    await pause(100);
  }
  throw new Error(`Timed out: ${description}${latest ? ` (${latest.message})` : ""}`);
}

function launch(command, args, options = {}) {
  const child = spawn(command, args, { stdio: ["ignore", "pipe", "pipe"], ...options });
  child.diagnostic = "";
  child.on("error", (error) => { child.diagnostic = error.message; });
  for (const output of [child.stdout, child.stderr]) {
    output.on("data", (data) => { child.diagnostic = (child.diagnostic + data).slice(-4096); });
  }
  children.push(child);
  return child;
}

async function cdp(url) {
  const socket = new WebSocket(url);
  const pending = new Map();
  let id = 0;
  socket.addEventListener("message", ({ data }) => {
    const message = JSON.parse(data);
    if (message.id) {
      const operation = pending.get(message.id);
      pending.delete(message.id);
      if (operation) message.error ? operation.reject(new Error(message.error.message)) : operation.resolve(message.result);
    }
    if (message.method === "Runtime.exceptionThrown") exceptions.push(message.params.exceptionDetails.text);
    if (message.method === "Network.webSocketFrameSent") {
      try {
        const frame = JSON.parse(message.params.response.payloadData);
        if (frame.type === "subscribe") sentSubscriptions.push(frame);
      } catch { /* WebSocket control frames are not JSON. */ }
    }
  });
  await once(socket, "open");
  connections.push(socket);
  const call = async (method, params = {}) => {
    const requestId = ++id;
    const result = new Promise((resolveResult, reject) => pending.set(requestId, { resolve: resolveResult, reject }));
    socket.send(JSON.stringify({ id: requestId, method, params }));
    let timer;
    try {
      return await Promise.race([result, new Promise((_, reject) => {
        timer = setTimeout(() => reject(new Error(`CDP timeout: ${method}`)), 5000);
      })]);
    } finally { clearTimeout(timer); pending.delete(requestId); }
  };
  const evaluate = async (expression) => {
    const result = await call("Runtime.evaluate", { expression, returnByValue: true, awaitPromise: true });
    if (result.exceptionDetails) throw new Error(result.exceptionDetails.text);
    return result.result.value;
  };
  return { call, evaluate };
}

try {
  const apiPort = await port();
  const cdpPort = await port();
  const origin = `http://127.0.0.1:${apiPort}`;
  const daemon = launch(resolve(process.env.ROVE_DAEMON || join(root, "target/debug/rove-daemon")), ["--demo"], {
    env: { ...process.env, ROVE_TOKEN: token, ROVE_LISTEN: `127.0.0.1:${apiPort}`, ROVE_DATABASE: join(directory, "fixture.db") },
  });
  await until(async () => {
    if (daemon.exitCode !== null) throw new Error(daemon.diagnostic);
    return (await fetch(`${origin}/health`, { signal: AbortSignal.timeout(1000) })).ok;
  }, "temporary daemon startup");
  const chrome = launch(process.env.CHROME_BIN || "google-chrome", [
    "--headless=new", "--no-sandbox", "--disable-gpu", "--disable-dev-shm-usage",
    "--disable-background-timer-throttling", "--disable-renderer-backgrounding",
    "--no-first-run", "--no-default-browser-check", "--remote-debugging-address=127.0.0.1",
    `--remote-debugging-port=${cdpPort}`, `--user-data-dir=${join(directory, "chrome")}`, "about:blank",
  ]);
  const version = await until(async () => {
    if (chrome.exitCode !== null) throw new Error(chrome.diagnostic);
    const response = await fetch(`http://127.0.0.1:${cdpPort}/json/version`, { signal: AbortSignal.timeout(1000) });
    return response.ok && response.json();
  }, "headless Chrome startup");

  async function page() {
    const target = await (await fetch(`http://127.0.0.1:${cdpPort}/json/new?about:blank`, { method: "PUT" })).json();
    const client = await cdp(target.webSocketDebuggerUrl);
    await client.call("Runtime.enable");
    await client.call("Network.enable");
    await client.call("Page.navigate", { url: `${origin}/debug/raw/` });
    await until(() => client.evaluate("document.readyState === 'complete' && Boolean(document.getElementById('token'))"), "debug page load");
    await client.evaluate(`document.getElementById('token').value = ${JSON.stringify(token)}; document.getElementById('connect-form').requestSubmit()`);
    try {
      await until(() => client.evaluate("document.getElementById('connection').textContent.includes('已连接')"), "authenticated stream");
    } catch (error) {
      const diagnostic = await client.evaluate("({ connection: document.getElementById('connection').textContent, error: document.getElementById('error').textContent })");
      throw new Error(`${error.message}: ${JSON.stringify({ ...diagnostic, exceptions })}`);
    }
    return client;
  }

  const primary = await page();
  const peer = await page();
  await primary.call("Page.bringToFront");
  assert.equal(await primary.evaluate("document.getElementById('approve').disabled"), false);
  await primary.evaluate("document.getElementById('approve').click()");
  await until(() => primary.evaluate("document.getElementById('receipt').textContent.includes('queued')"), "persisted approval receipt");
  await peer.call("Page.bringToFront");
  await until(() => peer.evaluate("JSON.parse(document.getElementById('request').textContent).delivery === 'queued'"), "peer sees the same committed decision");
  assert.equal(await peer.evaluate("document.getElementById('approve').disabled"), true);
  await primary.call("Page.bringToFront");
  const receipt = await primary.evaluate("document.getElementById('receipt').textContent");
  await primary.evaluate("document.getElementById('retry').click()");
  await until(() => primary.evaluate("!state.busy"), "idempotent retry response");
  assert.equal(await primary.evaluate("document.getElementById('receipt').textContent"), receipt);

  await primary.evaluate("state.socket.close()");
  await until(() => sentSubscriptions.some((subscription) => subscription.after === "2"), "cursor-based automatic reconnect");
  await until(() => primary.evaluate("document.getElementById('connection').textContent.includes('已连接')"), "reconnected state");
  await primary.call("Emulation.setDeviceMetricsOverride", { width: 390, height: 844, deviceScaleFactor: 1, mobile: true });
  assert.equal(await primary.evaluate("document.documentElement.scrollWidth <= innerWidth"), true);
  assert.equal(await primary.evaluate("localStorage.length + sessionStorage.length"), 0);
  const events = await (await fetch(`${origin}/v1/sessions/session-demo/events?after=0&limit=200`, { headers: { Authorization: `Bearer ${token}` } })).json();
  assert.equal(events.next_cursor, "2");
  assert.equal(events.items.filter((event) => event.payload.type === "decision_queued").length, 1);
  await primary.evaluate("document.getElementById('disconnect').click()");
  assert.equal(await primary.evaluate("document.getElementById('token').value"), "");
  await until(() => primary.evaluate("document.getElementById('approve').disabled"), "read-only controls after disconnect");
  assert.deepEqual(exceptions, []);
  console.log(JSON.stringify({
    browser: version.Browser,
    checks: ["two authenticated tabs", "approval updates peer", "same-ID retry", "cursor reconnect", "390px layout", "memory-only token", "disconnect read-only", "no JavaScript exceptions"],
    committed_decisions: 1,
  }, null, 2));
} finally {
  for (const connection of connections) connection.close();
  for (const child of children.reverse()) {
    if (!child.pid || child.exitCode !== null || child.signalCode !== null) continue;
    child.kill(child.spawnfile.endsWith("rove-daemon") ? "SIGINT" : "SIGTERM");
    await Promise.race([once(child, "exit"), pause(3000)]);
    if (child.exitCode === null && child.signalCode === null) { child.kill("SIGKILL"); await once(child, "exit"); }
  }
  await rm(directory, { recursive: true, force: true, maxRetries: 3, retryDelay: 100 });
}
