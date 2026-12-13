"use strict";

const element = (id) => document.getElementById(id);
const encoder = new TextEncoder();
const decoder = new TextDecoder();
const state = {
  token: "", socket: null, timer: null, generation: 0, cursor: null,
  session: null, sessionId: "", output: "", events: [], eventBytes: 0,
  online: false, busy: false, stopped: true, attempts: 0, lastCommand: null,
};
let renderPending = false;
let expiryTimer = null;

function clip(text, limit) {
  const bytes = encoder.encode(text);
  if (bytes.length <= limit) return text;
  let start = bytes.length - limit;
  while ((bytes[start] & 0xc0) === 0x80) start += 1;
  return decoder.decode(bytes.subarray(start));
}

function status(text) { element("connection").textContent = text; }
function failure(error) { element("error").textContent = error.message || String(error); }
function record(value) {
  const text = JSON.stringify(value, null, 2);
  const bytes = encoder.encode(text).length;
  state.events.push({ text, bytes });
  state.eventBytes += bytes;
  while (state.events.length > 64 || state.eventBytes > 256 * 1024) {
    state.eventBytes -= state.events.shift().bytes;
  }
}

function render() {
  renderPending = false;
  const session = state.session;
  const request = session?.pending;
  clearTimeout(expiryTimer);
  if (state.online && request?.delivery === "open" && request.expires_at_ms > Date.now()) {
    expiryTimer = setTimeout(scheduleRender, Math.min(request.expires_at_ms - Date.now() + 1, 2147483647));
  }
  element("identity").textContent = session ? JSON.stringify({
    id: session.id, machine: session.machine_id, agent: session.agent,
    runtime_epoch: session.runtime_epoch, cursor: state.cursor, phase: session.phase,
    capabilities: session.capabilities,
  }, null, 2) : "尚未读取服务端状态";
  element("request").textContent = request ? JSON.stringify(request, null, 2) : "无待处理请求";
  element("output").textContent = state.output;
  element("events").textContent = state.events.map((event) => event.text).join("\n\n");
  const actionable = state.online && !state.busy && request?.delivery === "open"
    && request.expires_at_ms > Date.now();
  element("approve").disabled = !(actionable && session.capabilities.approve && request.kind.type === "approval");
  element("reject").disabled = element("approve").disabled;
  element("send-answer").disabled = !(actionable && session.capabilities.answer && request.kind.type === "input");
  element("answer-label").hidden = request?.kind.type !== "input";
  element("retry").disabled = !state.online || state.busy || !state.lastCommand;
  element("refresh").disabled = state.stopped;
  element("disconnect").disabled = state.stopped;
}

function scheduleRender() {
  if (!renderPending) { renderPending = true; requestAnimationFrame(render); }
}

async function api(path, options = {}) {
  const response = await fetch(path, {
    ...options, cache: "no-store", credentials: "omit",
    headers: { Authorization: `Bearer ${state.token}`, ...options.headers },
  });
  const body = await response.json();
  if (!response.ok) throw new Error(`${response.status} / ${body.code}: ${body.message}`);
  return body;
}

function closeStream() {
  state.generation += 1;
  clearTimeout(state.timer);
  if (state.socket) { state.socket.onclose = null; state.socket.close(); state.socket = null; }
  state.online = false;
}

function apply(event) {
  if (!state.session || event.session_id !== state.session.id || event.runtime_epoch !== state.session.runtime_epoch) {
    throw new Error("会话身份已变化，需要重新同步");
  }
  const sequence = BigInt(event.sequence);
  const previous = BigInt(state.cursor);
  if (sequence <= previous) return;
  if (sequence !== previous + 1n) throw new Error("事件游标不连续，需要重新同步");
  const payload = event.payload;
  switch (payload.type) {
    case "output_delta": state.output = clip(state.output + payload.text, 64 * 1024); break;
    case "phase_changed": state.session.phase = payload.phase; break;
    case "request_opened":
      state.session.pending = payload.request;
      state.session.phase = payload.request.kind.type === "approval" ? "waiting_approval" : "waiting_input";
      break;
    case "decision_queued": if (state.session.pending) state.session.pending.delivery = "queued"; break;
    case "request_resolved": state.session.pending = null; state.session.phase = "running"; break;
    case "turn_finished":
      state.session.pending = null;
      state.session.phase = { completed: "idle", failed: "failed", interrupted: "stopped" }[payload.outcome];
      break;
    default: throw new Error(`未识别事件：${payload.type}`);
  }
  state.cursor = event.sequence;
  record(event);
}

function openStream() {
  closeStream();
  if (state.stopped || !state.sessionId) return;
  const generation = state.generation;
  const url = new URL("/v1/events", location.href);
  url.protocol = location.protocol === "https:" ? "wss:" : "ws:";
  const socket = new WebSocket(url);
  state.socket = socket;
  status(state.cursor === null ? "读取快照" : "补发 / 重连中");
  socket.onopen = () => {
    if (generation === state.generation) socket.send(JSON.stringify({ type: "authenticate", token: state.token }));
  };
  socket.onmessage = ({ data }) => {
    if (generation !== state.generation) return;
    try {
      const message = JSON.parse(data);
      switch (message.type) {
        case "authenticated": {
          const subscription = { type: "subscribe", protocol_major: 1, session_id: state.sessionId };
          if (state.cursor !== null && state.session) {
            subscription.runtime_epoch = state.session.runtime_epoch;
            subscription.after = state.cursor;
          }
          socket.send(JSON.stringify(subscription));
          break;
        }
        case "snapshot":
          state.session = message.session;
          state.cursor = message.session.last_seq;
          state.output = clip(message.session.output.chunks.join(""), 64 * 1024);
          state.events = []; state.eventBytes = 0;
          record({ type: "snapshot", cursor: state.cursor });
          break;
        case "event": apply(message.event); break;
        case "events": for (const event of message.items) apply(event); break;
        case "caught_up":
          if (message.cursor !== state.cursor) throw new Error("补发终点不一致");
          state.online = true;
          status("已连接 / 状态已同步");
          element("error").textContent = "";
          break;
        case "resync_required":
          state.cursor = null;
          throw new Error(`服务端要求重新同步：${message.code}`);
        case "error":
          if (["stale_runtime", "invalid_cursor"].includes(message.code)) state.cursor = null;
          else state.stopped = true;
          throw new Error(`${message.code}: ${message.message}`);
        default: throw new Error(`未识别响应：${message.type}`);
      }
      scheduleRender();
    } catch (error) {
      state.online = false;
      state.cursor = null;
      failure(error);
      socket.close();
      scheduleRender();
    }
  };
  socket.onerror = () => {
    if (generation === state.generation) failure(new Error("事件连接失败；检查服务端与网络"));
  };
  socket.onclose = () => {
    if (generation !== state.generation) return;
    state.online = false;
    if (!state.stopped && state.attempts < 5) {
      const delay = Math.min(500 * (2 ** state.attempts++), 5000);
      status(`已断线，${delay / 1000} 秒后按游标重连`);
      state.timer = setTimeout(openStream, delay);
    } else {
      status("已断开；点击连接重试");
    }
    scheduleRender();
  };
  scheduleRender();
}

async function loadSessions() {
  const generation = state.generation;
  const { items } = await api("/v1/sessions?limit=100");
  if (generation !== state.generation || state.stopped) return;
  const select = element("sessions");
  select.replaceChildren();
  for (const session of items) {
    const option = document.createElement("option");
    option.value = session.id;
    option.textContent = `${session.project} / ${session.agent} / ${session.id}`;
    select.append(option);
  }
  select.disabled = items.length === 0;
  if (!items.length) { status("已认证；暂无会话"); return; }
  select.value = items.some((session) => session.id === state.sessionId) ? state.sessionId : items[0].id;
  if (select.value !== state.sessionId || !state.socket) selectSession(select.value);
}

function selectSession(id) {
  closeStream();
  state.sessionId = id;
  state.session = null; state.cursor = null; state.output = "";
  state.events = []; state.eventBytes = 0; state.lastCommand = null; state.attempts = 0;
  element("receipt").textContent = "尚未提交决定";
  element("answer").value = "";
  newId();
  openStream();
}

function newId() {
  element("command-id").value = crypto.randomUUID();
}

async function decide(decision, retry = false) {
  if (!state.online || state.busy) return;
  const request = state.session?.pending;
  const command = retry ? state.lastCommand : {
    path: `/v1/sessions/${encodeURIComponent(state.sessionId)}/decisions`,
    body: JSON.stringify({
      command_id: element("command-id").value, runtime_epoch: state.session.runtime_epoch,
      request_id: request.id, revision: request.revision, decision,
    }),
  };
  if (!command) return;
  state.lastCommand = command;
  state.busy = true;
  const generation = state.generation;
  scheduleRender();
  try {
    const receipt = await api(command.path, { method: "POST", headers: { "Content-Type": "application/json" }, body: command.body });
    if (generation !== state.generation) return;
    element("receipt").textContent = `${JSON.stringify(receipt, null, 2)}\n已持久化，等待原生确认。`;
    element("error").textContent = "";
  } catch (error) {
    if (generation === state.generation) failure(error);
  } finally { state.busy = false; scheduleRender(); }
}

element("connect-form").addEventListener("submit", async (event) => {
  event.preventDefault();
  closeStream();
  state.token = element("token").value;
  state.stopped = false; state.attempts = 0;
  status("认证中");
  try { await loadSessions(); } catch (error) { state.stopped = true; status("连接失败"); failure(error); }
  scheduleRender();
});
element("disconnect").addEventListener("click", () => {
  state.stopped = true; closeStream(); state.token = ""; element("token").value = "";
  status("已主动断开，缓存只读"); scheduleRender();
});
element("refresh").addEventListener("click", () => loadSessions().catch(failure));
element("sessions").addEventListener("change", (event) => selectSession(event.target.value));
element("new-id").addEventListener("click", newId);
element("approve").addEventListener("click", () => decide({ type: "approve" }));
element("reject").addEventListener("click", () => decide({ type: "reject" }));
element("send-answer").addEventListener("click", () => decide({ type: "answer", text: element("answer").value }));
element("retry").addEventListener("click", () => decide(null, true));
window.addEventListener("pagehide", () => { state.stopped = true; closeStream(); });
newId();
render();
