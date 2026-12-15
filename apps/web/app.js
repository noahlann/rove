"use strict";

const $ = (id) => document.getElementById(id);
const make = (tag, className = "", text = "") => {
  const node = document.createElement(tag); node.className = className; node.textContent = text; return node;
};
const encoder = new TextEncoder();
const decoder = new TextDecoder();
const state = {
  token: "", tasks: [], workspaces: [], connected: false, engine: false, selected: null,
  task: null, socket: null, generation: 0, retries: 0, timer: null,
  sending: false, composing: false, draft: new Map(), nodes: new Map(), requests: new Map(),
  dirty: new Set(), raf: null, lastAttempt: null, lastOperation: null, ready: null, errorSource: null,
  mode: "managed_codex", capabilities: {}, listMode: "live", historyTasks: [], historyNext: null, historyBusy: false, historyGeneration: 0,
  pageCursor: null, pageTask: null,
  identity: { admin: false, control: false }, models: [], archiveView: false,
  notifications: [], notificationNext: null, notificationUnread: 0, notificationSeen: new Set(),
  preferences: { notify_waiting: true, notify_finished: true }, manageAttempt: null,
  autoFollow: true,
};
const labels = { idle: "已完成", starting: "正在发送", running: "正在执行", failed: "执行失败", interrupted: "已停止", offline: "会话已离线", archived: "已归档" };

function uuid() {
  const bytes = crypto.getRandomValues(new Uint8Array(16));
  bytes[6] = (bytes[6] & 15) | 64; bytes[8] = (bytes[8] & 63) | 128;
  const hex = Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}

function clip(text, limit = 16384) {
  const bytes = encoder.encode(text); if (bytes.length <= limit) return text;
  let offset = bytes.length - limit; while ((bytes[offset] & 192) === 128) offset++;
  return decoder.decode(bytes.subarray(offset));
}

function showError(error, operation = null, source = "operation") {
  $("error-banner").hidden = false; $("error-message").textContent = error.message || String(error);
  state.errorSource = source; state.lastOperation = operation; $("retry-action").hidden = !operation;
}

function clearError() { $("error-banner").hidden = true; state.lastOperation = null; state.errorSource = null; }

function nativeError(message) {
  if (message) showError(new Error(message), null, "native");
  else if (state.errorSource === "native") clearError();
}

async function api(path, body) {
  const response = await fetch(path, {
    method: body ? "POST" : "GET", credentials: "omit", cache: "no-store",
    headers: { Authorization: `Bearer ${state.token}`, ...(body ? { "Content-Type": "application/json" } : {}), ...(body?.command_id ? { "X-Rove-Command": body.command_id } : {}) },
    body: body ? JSON.stringify(body) : undefined,
  });
  const data = await response.json();
  if (!response.ok) {
    const error = new Error(data.message || `服务暂时不可用（${response.status}）`);
    error.code = data.code; throw error;
  }
  if (data.status === "rejected" || data.status === "uncertain") {
    const error = new Error(data.message || "Codex 的接收结果尚未确认，请重试原操作核对。");
    error.rejected = data.status === "rejected"; throw error;
  }
  return data;
}

function updateSummary(task) {
  if (task.status === "archived") { state.tasks = state.tasks.filter((old) => old.id !== task.id); state.historyTasks = state.historyTasks.filter((old) => old.id !== task.id); renderList(); return; }
  const index = state.tasks.findIndex((saved) => saved.id === task.id);
  if (index < 0) state.tasks.unshift(task); else state.tasks[index] = task;
  state.tasks.sort((left, right) => right.updated_at_ms - left.updated_at_ms);
  state.tasks = state.tasks.slice(0, 32); renderList(); updateAttentionCount();
}

function renderList() {
  let tasks = state.listMode !== "live" ? state.historyTasks.map((task) => state.tasks.find((live) => live.id === task.id && live.status !== "offline") || task) : state.tasks;
  if (state.listMode === "live") {
    const query = $("live-query").value.trim().toLocaleLowerCase(), status = $("live-status").value;
    tasks = tasks.filter(task => (!query || `${task.title} ${task.workspace.name} ${task.id}`.toLocaleLowerCase().includes(query)) && (status === "all" || status === "attention" && task.pending_count > 0 || status === "running" && ["running", "starting"].includes(task.status) || status === "idle" && ["idle", "interrupted", "failed"].includes(task.status) || status === "offline" && task.status === "offline"));
  }
  const nodes = tasks.map((task) => {
    const row = make("button", `task-row${task.id === state.selected ? " active" : ""}${task.pending_count ? " needs-attention" : ""}`);
    row.type = "button"; row.dataset.taskId = task.id;
    row.append(make("strong", "", task.title), make("small", "", `${task.workspace.name} · ${task.pending_count ? `${task.pending_count} 项待处理` : task.origin === "existing" ? `终端会话 · ${labels[task.status] || task.status}` : task.origin === "history" ? "历史记录" : labels[task.status] || task.status}`));
    row.disabled = state.sending;
    row.addEventListener("click", () => { if (!state.sending) selectTask(task.id).catch(showError); }); return row;
  });
  $("task-list").replaceChildren(...(nodes.length ? nodes : [make("p", "list-empty", state.historyBusy ? "正在读取原生会话…" : state.listMode === "history" ? "没有匹配的历史会话。" : "暂未发现活动会话，可刷新或新建任务。") ]));
  $("more-tasks").hidden = state.listMode === "live" || !state.historyNext;
  $("more-tasks").disabled = state.historyBusy;
}

function workspacePath() {
  const workspace = state.task?.workspace || state.workspaces.find((workspace) => workspace.id === $("workspace").value);
  if (state.task && workspace) { if (![...$("workspace").options].some(option => option.value === workspace.id)) { const option = make("option", "", workspace.name); option.value = workspace.id; $("workspace").append(option); } $("workspace").value = workspace.id; }
  $("workspace-path").textContent = workspace?.path || "";
}

function controls() {
  const task = state.task;
  const uploading = typeof uploadBusy !== "undefined" && uploadBusy;
  const live = !task || !["offline", "archived"].includes(task.status);
  const running = task && ["running", "starting"].includes(task.status);
  const available = state.identity.control && state.engine && state.connected && live && !state.sending && !state.archiveView;
  const steer = running && state.capabilities.steer && Boolean(task?.turn_id) && task?.status === "running";
  $("send").disabled = !available || uploading || (running && !steer) || Boolean(task?.requests?.length) || !(typeof composerHasInput === "function" ? composerHasInput() : $("prompt").value.trim());
  $("send").firstChild.textContent = state.sending ? "发送中 " : steer ? "补充 " : "发送 ";
  $("interrupt").hidden = !running; $("interrupt").disabled = !available || !task?.turn_id;
  $("new-task").disabled = state.sending || uploading || !state.identity.control;
  $("logout").disabled = state.sending || uploading;
  $("prompt").readOnly = state.sending && !task;
  for (const row of $("task-list").children) if (row.tagName === "BUTTON") row.disabled = state.sending || uploading;
  $("workspace").disabled = Boolean(task) || state.sending;
  $("model").disabled = $("effort").disabled = $("fast").disabled = running || state.sending || !state.identity.control || !live || state.archiveView;
  $("open-session").hidden = !task; $("open-session").disabled = state.sending;
  $("task-title").textContent = task?.title || "开始一项工作";
  $("task-meta").textContent = task ? `${task.workspace.name} · ${task.model || "Codex"} · ${!live || task.origin === "history" ? "原生历史记录" : task.origin === "existing" ? "与电脑终端共享原执行" : "Rove 创建的会话"}` : "从左侧接回已有会话，或新建任务。";
  const status = !state.connected ? "重新连接中" : task?.status === "archived" ? "会话已归档" : task?.requests?.length ? "需要你处理" : running ? "正在执行" : task?.status === "offline" ? "会话已离线" : "已连接";
  $("connection").textContent = status;
  $("connection").className = `connection ${task?.requests?.length ? "attention" : state.connected ? "online" : ""}`;
  $("working").hidden = !running;
  $("working").lastElementChild.textContent = task?.requests?.length ? `Codex 正在工作 · ${task.requests.length} 项待处理` : "Codex 正在工作";
  $("composer-hint").textContent = !state.identity.control ? "当前设备仅有查看权限。" : !state.connected ? "连接已断开，输入草稿会保留。" : state.archiveView || task?.status === "archived" ? "此会话已归档。取消归档后，可明确选择恢复执行。" : !live ? "此会话当前未运行；恢复后可继续工作，原生会话 ID 保持不变。" : task?.requests?.length ? "请先处理上方的请求；草稿会保留。" : steer ? "补充内容会送入电脑上正在执行的这一轮。" : running ? "Codex 正在执行，可以先写好下一条消息。" : "Enter 发送 · Shift + Enter 换行";
  $("resume-task").hidden = task?.status !== "offline" || !state.capabilities.cold_resume || state.archiveView;
  $("resume-task").disabled = state.sending || !state.connected || !state.identity.control;
  $("unarchive-task").hidden = !state.archiveView || !task;
  $("unarchive-task").disabled = state.sending || !state.connected || !state.identity.control;
  $("earlier-messages").hidden = !task?.history_cursor || !state.capabilities.history;
  $("composer-context").textContent = task?.workspace.name || state.workspaces.find((workspace) => workspace.id === $("workspace").value)?.name || "选择工作区";
  $("welcome").hidden = Boolean(task?.items.length);
  $("history-note").hidden = !task?.trimmed;
  workspacePath();
  if (typeof renderAttachments === "function") renderAttachments();
  if (typeof conversationControls === "function") conversationControls();
}

function inline(parent, text) {
  for (const part of text.split(/(\*\*[^*]+\*\*|`[^`]+`)/g)) {
    if (part.startsWith("**") && part.endsWith("**")) parent.append(make("strong", "", part.slice(2, -2)));
    else if (part.startsWith("`") && part.endsWith("`")) parent.append(make("code", "", part.slice(1, -1)));
    else parent.append(document.createTextNode(part));
  }
}

function rich(parent, text) {
  renderMarkdown(parent, text);
}

function itemNode(item) {
  const tool = ["command", "file", "tool"].includes(item.kind);
  const root = make(tool ? "details" : "article", tool ? "tool-card" : `message ${item.kind}`);
  root.dataset.itemId = item.id;
  let title, status, body, command;
  if (tool) {
    const summary = make("summary"); title = make("strong"); status = make("span"); summary.append(title, status); root.append(summary);
    const pre = make("pre", "tool-command"); command = make("code"); pre.append(command); root.append(pre);
    body = make("div", "tool-output"); root.append(body);
  } else {
    const heading = make("div", "message-heading");
    if (item.kind === "assistant") { const image = make("img"); image.src = "/rove-mark.svg"; image.alt = ""; heading.append(image); }
    heading.append(make("span", "", item.kind === "user" ? "你" : item.kind === "assistant" ? "Codex" : item.kind === "image" ? "图片" : item.kind === "plan" ? "执行计划" : "原生事件"));
    body = make("div", "message-body"); root.append(heading, body);
  }
  const note = make("p", "truncation", "输出较长，这里保留最近内容；完整记录仍在电脑上。"); note.hidden = true; root.append(note);
  return { root, body, title, status, command, note, item, tool };
}

function trimItems() {
  if (!state.task) return;
  while (state.task.items.length > 128 || state.task.items.reduce((sum, item) => sum + encoder.encode(item.text).length, 0) > 131072) {
    const item = state.task.items.shift(); const node = state.nodes.get(item.id);
    if (node) { releaseMedia(node.root); node.root.remove(); state.nodes.delete(item.id); }
    state.task.trimmed = true;
  }
}

function paintItems() {
  state.raf = null;
  const container = $("conversation");
  const follow = state.autoFollow;
  for (const id of state.dirty) {
    const node = state.nodes.get(id); if (!node) continue;
    const item = node.item;
    if (node.tool) {
      node.title.textContent = item.kind === "command" ? item.command || "运行命令" : item.kind === "file" ? "文件修改" : item.text || "调用工具";
      node.status.textContent = item.exit_code !== null && item.exit_code !== undefined ? `退出 ${item.exit_code}` : item.status === "completed" ? "完成" : item.status === "failed" ? "失败" : "执行中";
      node.command.parentElement.hidden = !item.command;
      if (item.command && node.command.textContent !== item.command) highlightCode(node.command, item.command, "bash");
    }
    renderRichItem(node, item);
    node.note.hidden = !item.truncated;
  }
  state.dirty.clear(); trimItems(); controls();
  if (follow) container.scrollTop = container.scrollHeight;
}

function dirty(id) { state.dirty.add(id); if (!state.raf) state.raf = requestAnimationFrame(paintItems); }

function putItem(item) {
  const existing = state.task.items.findIndex((old) => old.id === item.id);
  if (existing < 0) state.task.items.push(item); else state.task.items[existing] = item;
  let node = state.nodes.get(item.id);
  if (!node) { node = itemNode(item); state.nodes.set(item.id, node); $("messages").append(node.root); }
  node.item = item; dirty(item.id);
}

function details(task) {
  $("session-details").replaceChildren();
  for (const [label, value] of [["接入方式", task.origin === "existing" ? "连接电脑终端已使用的同一个 Codex 引擎" : task.status === "offline" ? "原生历史记录；恢复会话会开始新执行" : state.mode === "shared_codex" ? "在电脑共享 Codex 引擎中新建的会话" : "Rove 启动的独立原生 Codex 会话"], ["工作目录", task.workspace.path], ["模型", task.model], ["原生会话 ID", task.id], ["执行身份", task.runtime_epoch]]) {
    $("session-details").append(make("dt", "", label), make("dd", "", value));
  }
}

function renderSnapshot(task) {
  releaseMedia($("messages"));
  const items = task.items;
  state.task = { ...task, items: [] }; state.nodes.clear(); state.dirty.clear(); state.requests.clear();
  $("messages").replaceChildren(); $("requests").replaceChildren();
  for (const item of items) putItem(item);
  details(task); renderEfforts(); renderRequests(); controls(); nativeError(task.error);
  requestAnimationFrame(() => { $("conversation").scrollTop = $("conversation").scrollHeight; });
}

function requestCard(request) {
  const card = make("section", "request-card"); card.dataset.requestId = request.id;
  card.append(make("h2", "", request.kind === "native_only" ? "需要在电脑端处理" : request.kind === "question" ? "Codex 有一个问题" : request.kind === "permissions" ? "Codex 请求额外权限" : request.kind === "file" ? "Codex 需要确认文件修改" : "Codex 想运行一条命令"));
  if (request.reason) card.append(make("p", "", request.reason));
  if (request.command) card.append(make("pre", "", request.command));
  if (request.cwd) card.append(make("p", "request-path", `工作目录：${request.cwd}`));
  if (request.scope) card.append(make("p", "request-path", `原生请求的写入范围：${request.scope}`));
  const fields = [];
  if (request.kind === "permissions") {
    const permissions = request.permissions || {};
    if (permissions.network?.enabled) card.append(make("p", "", "允许本轮执行访问网络。"));
    for (const [key, label] of [["read", "读取"], ["write", "写入"]]) for (const path of permissions.fileSystem?.[key] || []) card.append(make("p", "request-path", `${label}：${path}`));
    for (const entry of permissions.fileSystem?.entries || []) card.append(make("p", "request-path", `${entry.access || entry.mode || "文件访问"}：${typeof entry.path === "string" ? entry.path : JSON.stringify(entry.path)}`));
    card.append(make("p", "", "授权范围仅限当前轮次。"));
  }
  if (request.kind === "file") {
    const file = state.task.items.find((item) => item.id === request.item_id);
    if (file?.text) { const changes = make("details"); changes.append(make("summary", "", "查看修改内容"), make("pre", "", file.text)); card.append(changes); }
  }
  if (request.kind === "question") {
    for (const question of request.questions || []) {
      const group = make("fieldset"); group.append(make("legend", "", question.question));
      const inputs = [];
      if (question.options?.length) {
        for (const option of question.options) {
          const label = make("label", "question-option"); const input = make("input"); input.type = "radio"; input.name = `${request.id}-${question.id}`; input.value = option.label;
          label.append(input, make("span", "", option.description ? `${option.label} · ${option.description}` : option.label)); group.append(label); inputs.push(input);
        }
      }
      let free = null;
      if (!question.options?.length || question.isOther) { free = make("textarea", "question-text"); free.setAttribute("aria-label", question.question); free.maxLength = 8192; group.append(free); }
      fields.push({ id: question.id, inputs, free }); card.append(group);
    }
  }
  const actions = make("div", "request-actions"); const feedback = make("span", "request-feedback"); feedback.setAttribute("role", "status");
  const reject = make("button", "secondary-button", "拒绝"); reject.type = "button";
  const approve = make("button", "primary-button", request.kind === "question" ? "提交回答" : request.kind === "permissions" ? "允许本轮所示权限" : request.scope ? "允许所示范围" : "允许本次"); approve.type = "button";
  approve.hidden = reject.hidden = request.kind === "native_only";
  if (request.kind !== "question") actions.append(reject);
  actions.prepend(feedback); actions.append(approve); card.append(actions);
  const entry = { card, request, fields, approve, reject, feedback, busy: false, operation: null };
  approve.addEventListener("click", () => decide(entry, "approve"));
  reject.addEventListener("click", () => decide(entry, "reject"));
  return entry;
}

function renderRequests() {
  const current = new Set(state.task?.requests.map((request) => request.id));
  for (const [id, entry] of state.requests) if (!current.has(id)) { entry.card.remove(); state.requests.delete(id); }
  for (const request of state.task?.requests || []) {
    let entry = state.requests.get(request.id);
    if (!entry) { entry = requestCard(request); state.requests.set(request.id, entry); $("requests").append(entry.card); }
    entry.request = request;
    const enabled = state.identity.control && request.kind !== "native_only" && state.connected && request.status === "open" && !entry.busy && state.task.status !== "offline";
    entry.approve.disabled = !enabled; entry.reject.disabled = !enabled || Boolean(entry.operation);
    if (request.status !== "open") entry.feedback.textContent = request.status === "sending" ? "已提交，等待 Codex 接收…" : "此请求当前不可操作";
  }
  $("requests").hidden = !current.size;
}

async function decide(entry, decision) {
  if (entry.busy || !state.connected || entry.request.status !== "open") return;
  const request = entry.request; const task = state.task;
  let answers;
  if (request.kind === "question") {
    answers = Object.create(null);
    for (const field of entry.fields) {
      const value = field.free?.value.trim() || field.inputs.find((input) => input.checked)?.value;
      if (!value) { entry.feedback.textContent = "请先回答每个问题。"; return; }
      answers[field.id] = { answers: [value] };
    }
  }
  const operation = entry.operation || { path: `/v1/tasks/${encodeURIComponent(task.id)}/requests/${encodeURIComponent(request.id)}/decisions`, body: { command_id: uuid(), runtime_epoch: task.runtime_epoch, decision, ...(answers ? { answers } : {}) } };
  entry.operation = operation; entry.busy = true; entry.feedback.textContent = "正在提交…"; renderRequests();
  try { await api(operation.path, operation.body); entry.feedback.textContent = "已发送，等待 Codex 接收…"; }
  catch (error) { entry.feedback.textContent = error.message; entry.approve.textContent = "重试原决定"; }
  finally { entry.busy = false; renderRequests(); }
}

function closeStream() {
  state.generation++; clearTimeout(state.timer); state.connected = false;
  if (state.ready) { state.ready.reject(new Error("连接已切换，输入草稿已保留")); state.ready = null; }
  if (state.socket) { state.socket.onclose = null; state.socket.close(); state.socket = null; }
}

function stream() {
  const generation = state.generation;
  const url = new URL("/v1/workbench/events", location.href); url.protocol = location.protocol === "https:" ? "wss:" : "ws:";
  const socket = new WebSocket(url); state.socket = socket;
  socket.onopen = () => { if (generation === state.generation) socket.send(JSON.stringify({ type: "authenticate", token: state.token })); };
  socket.onmessage = ({ data }) => {
    if (generation !== state.generation) return;
    try {
      const message = JSON.parse(data);
      if (message.type === "authenticated") socket.send(JSON.stringify({ type: "subscribe", protocol_major: 1, session_id: state.selected || "*" }));
      else if (message.type === "overview") { state.tasks = message.tasks; state.engine = message.connected; renderList(); updateAttentionCount(); }
      else if (message.type === "notification") receiveNotification(message.notification, true);
      else if (message.type === "task_snapshot") renderSnapshot(message.task);
      else if (message.type === "caught_up") {
        state.connected = true; if (state.ready) { state.ready.resolve(); state.ready = null; } controls(); renderRequests();
      } else if (message.type === "summary") updateSummary(message.task);
      else if (message.type === "update") {
        if (message.task_id !== state.task?.id) return;
        if (BigInt(message.cursor) <= BigInt(state.task.cursor)) return;
        if (BigInt(message.cursor) !== BigInt(state.task.cursor) + 1n) throw new Error("连接需要重新同步，草稿已保留。");
        state.task.cursor = message.cursor;
        const event = message.event;
        if (event.type === "state") {
          Object.assign(state.task, event.task, { requests: event.requests, turn_id: event.turn_id, error: event.error, collaboration_mode: event.collaboration_mode, effort: event.effort, service_tier: event.service_tier, goal: event.goal });
          renderFast();
          updateSummary(event.task); renderRequests(); controls();
          nativeError(event.error);
        } else if (event.type === "item") putItem(event.item);
        else if (event.type === "delta") {
          const node = state.nodes.get(event.item_id);
          if (node) { const text = node.item.text + event.text; node.item.truncated ||= encoder.encode(text).length > 16384; node.item.text = clip(text); dirty(event.item_id); }
        }
      } else if (message.type === "error" && message.code === "unauthorized") { disconnectIdentity("设备授权已失效，请重新连接。"); return; }
      else if (message.type === "error" || message.type === "resync_required") throw new Error(message.message || "连接正在重新同步。");
    } catch (error) { showError(error); socket.close(); }
  };
  socket.onerror = () => { if (generation === state.generation) showError(new Error("连接暂时不可用，草稿已保留。")); };
  socket.onclose = () => {
    if (generation !== state.generation) return;
    state.connected = false; controls(); renderRequests();
    if (state.token && state.retries++ < 5) state.timer = setTimeout(stream, Math.min(500 * (2 ** state.retries), 5000));
    else {
      const error = new Error("连接已断开，请重新连接工作台。"); showError(error);
      if (state.ready) { state.ready.reject(error); state.ready = null; }
    }
  };
}

function stashDraft() { state.draft.set(state.selected || "new", $("prompt").value); }

async function selectTask(id, archived = state.listMode === "archived", uploadTransition = false) {
  if (typeof uploadBusy !== "undefined" && uploadBusy && id !== state.selected && !uploadTransition) throw new Error("附件正在上传，请完成或取消后再切换会话。");
  state.autoFollow = true;
  stashDraft(); closeStream(); state.selected = id; state.retries = 0; state.task = null;
  delete $("fast").dataset.override;
  state.archiveView = archived; $("model").value = ""; $("effort").value = ""; renderEfforts();
  $("collaboration-mode").value = "";
  $("prompt").value = state.draft.get(id) || "";
  history.replaceState(null, "", `#task=${encodeURIComponent(id)}${archived ? "&archived=1" : ""}`);
  document.body.classList.remove("menu-open"); $("menu-toggle").setAttribute("aria-expanded", "false");
  clearError(); renderList(); controls();
  const ready = new Promise((resolve, reject) => { state.ready = { resolve, reject }; });
  stream(); return ready;
}

function newTask(internal = false) {
  if (state.sending && internal !== true) return;
  if (typeof uploadBusy !== "undefined" && uploadBusy) { showError(new Error("附件正在上传，请完成或取消后再新建会话。")); return; }
  state.autoFollow = true;
  stashDraft(); closeStream(); state.selected = null; state.task = null; state.connected = state.engine;
  state.archiveView = false;
  delete $("fast").dataset.override;
  renderEfforts();
  $("collaboration-mode").value = "";
  releaseMedia($("messages"));
  if (!state.workspaces.some(workspace => workspace.id === $("workspace").value)) $("workspace").value = state.workspaces[0]?.id || "";
  state.nodes.clear(); state.requests.clear(); state.dirty.clear();
  $("messages").replaceChildren(); $("requests").replaceChildren(); $("requests").hidden = true;
  $("prompt").value = state.draft.get("new") || ""; $("session-details").replaceChildren();
  history.replaceState(null, "", location.pathname); clearError(); renderList(); controls();
  document.body.classList.remove("menu-open"); $("menu-toggle").setAttribute("aria-expanded", "false"); $("prompt").focus();
  if (state.token) stream();
}

async function load() {
  const data = await api("/v1/workbench");
  state.engine = data.connected; state.workspaces = data.workspaces; state.tasks = data.tasks;
  state.mode = data.mode; state.capabilities = data.capabilities || {};
  const selectedWorkspace = $("workspace").value;
  $("workspace").replaceChildren(...data.workspaces.map((workspace) => { const option = make("option", "", workspace.name); option.value = workspace.id; return option; }));
  if (data.workspaces.some((workspace) => workspace.id === selectedWorkspace)) $("workspace").value = selectedWorkspace;
  $("engine-label").textContent = data.connected ? `Codex ${data.version} · ${data.mode === "shared_codex" ? "已连接终端引擎" : "独立引擎"}` : "Codex 连接中断";
  $("past-tasks").disabled = !state.capabilities.history;
  $("archived-tasks").disabled = !state.capabilities.unarchive;
  if (data.error) showError(new Error(data.error));
  renderList(); controls(); updateAttentionCount();
}

async function sendMessage(event) {
  event.preventDefault();
  const text = $("prompt").value; if (!composerHasInput() || state.sending || !state.connected) return;
  if (!state.identity.control) return;
  const settings = { ...($("model").value ? { model: $("model").value } : {}), ...($("effort").value ? { effort: $("effort").value } : {}), ...($("collaboration-mode").value ? { collaboration_mode: $("collaboration-mode").value } : {}) };
  if (!$("fast").hidden && $("fast").dataset.override !== undefined) settings.fast = $("fast").checked;
  if (encoder.encode(text).length > 8192) { showError(new Error("单条消息最多 8 KiB，请缩短后发送。")); return; }
  state.sending = true; clearError(); controls();
  let operation;
  try {
    if (!state.task) {
      const workspace = $("workspace").value;
      operation = state.lastAttempt?.kind === "create" && state.lastAttempt.workspace === workspace ? state.lastAttempt.operation : { path: "/v1/tasks", body: { command_id: uuid(), workspace_id: workspace, ...(settings.model ? { model: settings.model } : {}) } };
      state.lastAttempt = { kind: "create", workspace, operation };
      const receipt = await api(operation.path, operation.body);
      await load(); await selectTask(receipt.task_id);
      $("prompt").value = text;
      state.lastAttempt = null;
    }
    const task = state.task;
    if (!task || !["idle", "failed", "interrupted", ...(state.capabilities.steer && task.turn_id ? ["running"] : [])].includes(task.status)) throw new Error("当前会话暂不可输入，请先连接或恢复会话。");
    const input = orderedInput(task.id);
    const payload = { runtime_epoch: task.runtime_epoch, history_generation: task.history_generation || "", input, ...(task.status === "running" ? { turn_id: task.turn_id } : settings) }, key = JSON.stringify([task.id, payload]);
    operation = state.lastAttempt?.kind === "message" && state.lastAttempt.key === key ? state.lastAttempt.operation : { path: `/v1/tasks/${encodeURIComponent(task.id)}/messages`, body: { command_id: uuid(), ...payload } };
    state.lastAttempt = { kind: "message", key, operation };
    await api(operation.path, operation.body);
    if (state.selected === task.id && "fast" in payload) delete $("fast").dataset.override;
    sentAttachments(task.id, input.filter(part => part.file_id).map(part => part.file_id));
    clearInputParts(task.id);
    state.lastAttempt = null;
    if (state.selected === task.id && $("prompt").value === text) { $("prompt").value = ""; state.draft.set(task.id, ""); state.draft.set("new", ""); }
  } catch (error) {
    if (error.rejected) state.lastAttempt = null;
    showError(error, operation);
  } finally { state.sending = false; controls(); }
}

$("login-form").addEventListener("submit", async (event) => {
  event.preventDefault(); $("login-button").disabled = true; $("login-error").textContent = "正在连接…";
  state.token = $("access-key").value;
  try {
    state.identity = await api("/v1/identity");
    state.preferences = (await api("/v1/settings")).notifications;
    await load(); await loadCatalog(); await loadNotifications(); $("login").hidden = true; $("app-shell").inert = false;
    $("access-key").value = ""; state.connected = state.engine;
    const route = new URLSearchParams(location.hash.slice(1)), requested = route.get("task");
    const selected = state.tasks.find((task) => task.status !== "offline");
    try {
      const notice = route.get("notice");
      if (notice && /^[a-f0-9]{32}$/.test(notice)) {
        $("notifications-dialog").showModal();
        try {
          const live = await api("/v1/push/route/" + notice);
          await openNotice(state.notifications.find(n => n.id === live.id) || live);
        } catch (error) { $("notification-state").textContent = error.message; }
      } else if (requested) await selectTask(requested, route.get("archived") === "1");
      else if (selected) await selectTask(selected.id, false); else newTask();
    } catch (error) { showError(error); }
  } catch (error) { $("login-error").textContent = error.code === "unauthorized" ? "连接密钥不正确，请重新输入。" : error.message; }
  finally { $("login-button").disabled = false; controls(); }
});
$("composer").addEventListener("submit", sendMessage);
$("prompt").addEventListener("input", () => { stashDraft(); controls(); });
$("prompt").addEventListener("compositionstart", () => { state.composing = true; });
$("prompt").addEventListener("compositionend", () => { state.composing = false; });
$("prompt").addEventListener("keydown", (event) => {
  if (event.key === "Enter" && !event.shiftKey && !event.isComposing && !state.composing && event.keyCode !== 229) { event.preventDefault(); if (!$("send").disabled) $("composer").requestSubmit(); }
});
$("new-task").addEventListener("click", newTask);
$("workspace").addEventListener("change", controls);
$("refresh-tasks").addEventListener("click", () => load().then(() => state.listMode !== "live" ? loadHistory(false) : undefined).catch(showError));
async function loadHistory(append = false) {
  const generation = ++state.historyGeneration;
  state.historyBusy = true; renderList();
  try {
    const query = new URLSearchParams();
    if (state.listMode === "archived") query.set("archived", "true");
    if (append && state.historyNext) query.set("cursor", state.historyNext);
    if ($("history-query").value.trim()) query.set("search", $("history-query").value.trim());
    const page = await api(`/v1/workbench/history?${query}`);
    if (generation !== state.historyGeneration) return;
    state.historyTasks = [...(append ? state.historyTasks : []), ...page.items].slice(-128); state.historyNext = page.next_cursor;
  } catch (error) { if (generation === state.historyGeneration) showError(error); }
  finally { if (generation === state.historyGeneration) { state.historyBusy = false; renderList(); } }
}
$("past-tasks").addEventListener("click", () => {
  state.listMode = "history"; $("history-search").hidden = false;
  $("live-filters").hidden = true; $("archived-tasks").setAttribute("aria-pressed", "false");
  $("live-tasks").setAttribute("aria-pressed", "false"); $("past-tasks").setAttribute("aria-pressed", "true"); loadHistory();
});
$("live-tasks").addEventListener("click", () => {
  state.listMode = "live"; $("history-search").hidden = true;
  $("live-filters").hidden = false; $("archived-tasks").setAttribute("aria-pressed", "false");
  $("live-tasks").setAttribute("aria-pressed", "true"); $("past-tasks").setAttribute("aria-pressed", "false"); renderList();
});
$("history-search").addEventListener("submit", (event) => { event.preventDefault(); loadHistory(); });
$("more-tasks").addEventListener("click", () => loadHistory(true));
$("resume-task").addEventListener("click", async () => {
  const task = state.task; if (!task || task.status !== "offline" || state.sending) return;
  state.sending = true; controls();
  const operation = { path: `/v1/tasks/${encodeURIComponent(task.id)}/resume`, body: { command_id: uuid(), runtime_epoch: task.runtime_epoch } };
  try { await api(operation.path, operation.body); await load(); await selectTask(task.id); }
  catch (error) { showError(error, operation); }
  finally { state.sending = false; controls(); }
});
async function historyPage() {
  const taskId = state.pageTask, cursor = state.pageCursor;
  if (!taskId || !cursor) return;
  $("previous-page").disabled = true; $("history-page-status").textContent = "正在读取原生记录…";
  try {
    const page = await api(`/v1/tasks/${encodeURIComponent(taskId)}/history?${new URLSearchParams({ cursor })}`);
    if (taskId !== state.pageTask || !$("history-dialog").open) return;
    state.pageCursor = page.next_cursor;
    const nodes = page.items.map((item) => {
      const node = itemNode(item);
      if (node.tool) { node.title.textContent = item.command || (item.kind === "file" ? "文件修改" : "工具调用"); node.status.textContent = item.exit_code == null ? item.status : `退出 ${item.exit_code}`; node.command.parentElement.hidden = !item.command; if (item.command) highlightCode(node.command, item.command, "bash"); }
      renderRichItem(node, item, taskId);
      node.note.hidden = !item.truncated; return node.root;
    });
    releaseMedia($("history-messages")); $("history-messages").replaceChildren(...(nodes.length ? nodes : [make("p", "", "本页没有可显示的消息，可继续往前查看。") ]));
    $("history-page-status").textContent = page.next_cursor ? "每次读取一页，保持当前执行继续同步。" : "已到最早记录。";
  } catch (error) { $("history-page-status").textContent = error.message; }
  finally { $("previous-page").disabled = !state.pageCursor; }
}
$("earlier-messages").addEventListener("click", () => { state.pageTask = state.task.id; state.pageCursor = state.task.history_cursor; $("history-dialog").showModal(); historyPage(); });
$("previous-page").addEventListener("click", historyPage);
$("close-history").addEventListener("click", () => { releaseMedia($("history-messages")); $("history-dialog").close(); state.pageTask = null; });
$("interrupt").addEventListener("click", async () => {
  const task = state.task; if (!task?.turn_id || !state.connected) return;
  const operation = { path: `/v1/tasks/${encodeURIComponent(task.id)}/interrupt`, body: { command_id: uuid(), runtime_epoch: task.runtime_epoch, turn_id: task.turn_id } };
  $("interrupt").disabled = true;
  try { await api(operation.path, operation.body); } catch (error) { showError(error, operation); } finally { controls(); }
});
$("retry-action").addEventListener("click", async () => {
  const operation = state.lastOperation; if (!operation) return;
  $("retry-action").disabled = true;
  try { await api(operation.path, operation.body); clearError(); await load(); } catch (error) { showError(error, operation); } finally { $("retry-action").disabled = false; }
});
$("dismiss-error").addEventListener("click", clearError);
$("menu-toggle").addEventListener("click", () => { const open = document.body.classList.toggle("menu-open"); $("menu-toggle").setAttribute("aria-expanded", String(open)); });
$("logout").addEventListener("click", () => {
  disconnectIdentity("");
});
for (const button of document.querySelectorAll("[data-suggestion]")) button.addEventListener("click", () => {
  if (state.sending) return;
  if (button.dataset.suggestion === "rove") { if (state.task) newTask(); $("workspace").value = "rove"; }
  $("prompt").value = {
    explore: "请查看当前工作区，概述这里的文件和用途。",
    build: "请在当前工作区创建一个 Python 待办事项命令行程序，支持添加、列出和完成任务，并运行测试检查结果。",
    rove: "请阅读 Rove 项目的 README 和 Cargo.toml，用中文解释项目架构，以及目前已经实现了哪些能力。",
  }[button.dataset.suggestion]; stashDraft(); controls(); $("prompt").focus();
});
function theme(dark) { document.documentElement.dataset.theme = dark ? "dark" : "light"; $("theme-toggle").textContent = dark ? "浅色" : "深色"; }
theme(matchMedia("(prefers-color-scheme: dark)").matches);
$("theme-toggle").addEventListener("click", () => theme(document.documentElement.dataset.theme !== "dark"));
window.addEventListener("pagehide", () => { state.token = ""; closeStream(); });
controls();
