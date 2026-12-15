"use strict";

const requestLabels = { command: "命令审批", file: "文件修改", question: "需要回答", permissions: "额外权限", native_only: "电脑端处理" };
function operationResult(message) { $("operation-result").textContent = message; $("operation-result").hidden = !message; }
function disconnectIdentity(message) {
  uploadCancel?.abort(); fileDrafts.clear(); inputParts.clear(); releaseMedia(document.body); clearTerminalIdentity();
  stashDraft(); closeStream(); state.token = ""; state.engine = false; state.identity = { admin: false, control: false };
  for (const dialog of document.querySelectorAll("dialog[open]")) dialog.close();
  clearTicket(); $("pair-ticket").value = "";
  state.notifications = []; state.notificationSeen.clear(); state.notificationUnread = 0; renderNotifications();
  $("login").hidden = false; $("app-shell").inert = true; $("login-error").textContent = message; $("access-key").focus(); controls();
}
function updateAttentionCount() {
  const count = state.tasks.reduce((sum, task) => sum + task.pending_count, 0);
  $("attention-count").textContent = count; $("open-attention").classList.toggle("has-items", count > 0);
}
function selectedModel() {
  const id = $("model").value || state.task?.model;
  return state.models.find(model => id ? model.id === id : model.default);
}
function renderFast() {
  const model = selectedModel();
  const fast = $("fast");
  const tier = state.task && (!$("model").value || state.task.model === $("model").value)
    ? state.task.service_tier : model?.default_tier;
  const active = Boolean(tier && (tier === model?.fast_tier || tier === "priority" || tier === "fast"));
  fast.hidden = $("fast-label").hidden = !model?.fast_tier && !active;
  if (fast.hidden) delete fast.dataset.override;
  fast.checked = fast.dataset.override === undefined ? active : fast.dataset.override === "true";
}
$("fast").addEventListener("change", () => { $("fast").dataset.override = String($("fast").checked); });
function renderEfforts() {
  const selected = selectedModel();
  renderFast();
  const previous = $("effort").value;
  $("effort").replaceChildren(make("option", "", "沿用原生设置")); $("effort").firstChild.value = "";
  for (const effort of selected?.efforts || []) { const option = make("option", "", effort.reasoningEffort); option.value = effort.reasoningEffort; option.title = effort.description || ""; $("effort").append(option); }
  if ([...$("effort").options].some(option => option.value === previous)) $("effort").value = previous;
}
async function loadCatalog() {
  const catalog = await api("/v1/workbench/catalog"); state.models = catalog.models;
  const previous = $("model").value;
  const inherited = make("option", "", "沿用原生设置"); inherited.value = "";
  $("model").replaceChildren(inherited, ...catalog.models.map(model => { const option = make("option", "", model.name || model.id); option.value = model.id; return option; }));
  if (catalog.models.some(model => model.id === previous)) $("model").value = previous;
  renderEfforts();
  if (catalog.error) showError(new Error(catalog.error));
}
$("model").addEventListener("change", () => {
  delete $("fast").dataset.override;
  $("effort").value = "";
  renderEfforts();
});
$("live-query").addEventListener("input", renderList);
$("live-status").addEventListener("change", renderList);
for (const button of document.querySelectorAll("[data-close]")) button.addEventListener("click", () => $(button.dataset.close).close());
$("archived-tasks").addEventListener("click", () => {
  state.listMode = "archived"; $("history-search").hidden = false; $("live-filters").hidden = true;
  for (const id of ["live-tasks", "past-tasks", "archived-tasks"]) $(id).setAttribute("aria-pressed", String(id === "archived-tasks"));
  loadHistory();
});

$("open-session").addEventListener("click", () => {
  if (!state.task) return;
  $("session-name").value = state.task.title; $("session-operation-state").textContent = "";
  $("rename-form").querySelector("button").disabled = !state.identity.control;
  $("archive-task").hidden = state.archiveView;
  $("archive-task").disabled = !state.identity.control || ["running", "starting"].includes(state.task.status) || state.task.requests.length > 0;
  if ($("archive-task").disabled && state.identity.control) $("session-operation-state").textContent = "当前回合或待处理请求尚未结束，请先处理后再归档。";
  $("session-dialog").showModal();
});
async function manageSession(kind, text) {
  const task = state.task; if (!task || state.sending || !state.identity.control) return;
  const key = JSON.stringify([kind, task.id, text]);
  const operation = state.manageAttempt?.key === key ? state.manageAttempt.operation : { path: `/v1/tasks/${encodeURIComponent(task.id)}/manage/${kind}`, body: { command_id: uuid(), runtime_epoch: task.runtime_epoch, ...(text ? { text } : {}) } };
  state.manageAttempt = { key, operation }; state.sending = true; controls(); $("session-operation-state").textContent = "正在提交…";
  try {
    await api(operation.path, operation.body); state.manageAttempt = null;
    $("session-dialog").close();
    if (kind === "archive") { newTask(true); await load(); operationResult("会话已归档，可在“已归档”列表取消归档。"); }
    else { await load(); await selectTask(task.id, kind === "unarchive" ? false : state.archiveView); operationResult(kind === "rename" ? "会话名称已保存。" : "已取消归档。点击“恢复此会话”后才会继续执行。"); }
  } catch (error) { $("session-operation-state").textContent = error.message; showError(error, operation); }
  finally { state.sending = false; controls(); }
}
$("rename-form").addEventListener("submit", event => { event.preventDefault(); manageSession("rename", $("session-name").value.trim()); });
$("archive-task").addEventListener("click", () => manageSession("archive"));
$("unarchive-task").addEventListener("click", () => manageSession("unarchive"));

async function loadAttention() {
  $("attention-state").textContent = "正在读取当前请求…";
  try {
    const requests = await api("/v1/workbench/attention");
    $("attention-state").textContent = requests.length ? `${requests.length} 项需要处理` : "当前没有待处理请求。";
    const groups = new Map();
    for (const request of requests) { if (!groups.has(request.task_id)) groups.set(request.task_id, []); groups.get(request.task_id).push(request); }
    $("attention-list").replaceChildren(...[...groups.values()].map(requests => {
      const group = make("section", "management-card"); group.append(make("strong", "", requests[0].title));
      for (const request of requests) {
        const button = make("button", "management-row", `${requestLabels[request.kind] || "待处理请求"} · ${request.workspace}${request.status === "sending" ? " · 等待原生确认" : ""}`); button.type = "button";
        button.addEventListener("click", async () => {
          try { await selectTask(request.task_id, false); $("attention-dialog").close(); const entry = state.requests.get(request.request_id); if (entry) entry.card.scrollIntoView({ block: "center" }); else operationResult("此请求已被处理，已显示会话最新状态。"); }
          catch (error) { $("attention-state").textContent = error.message; }
        }); group.append(button);
      }
      return group;
    }));
  } catch (error) { $("attention-state").textContent = error.message; }
}
$("open-attention").addEventListener("click", () => { $("attention-dialog").showModal(); loadAttention(); });
$("refresh-attention").addEventListener("click", loadAttention);

function notificationTitle(notice) {
  return ({attention:"Codex 需要你处理", completed:"Codex 本轮已完成",failed:"Codex 本轮执行失败",interrupted:"Codex 本轮已停止",
    hook_permission_requested:"原生端需要权限 · 只读",hook_notification:"原生提醒 · 只读",hook_failed:"原生执行失败 · 只读",hook_turn_stopped:"原生回合停止 · 只读",native_permission:"原生工具审批"})[notice.kind] || "会话更新";
}
async function openNotice(notice) {
  const path = `/v1/notifications/${encodeURIComponent(notice.id)}`;
  const current = await api(path);
  await api(path + "/read", {});
  if (!notice.read_at_ms) state.notificationUnread = Math.max(0, state.notificationUnread - 1);
  const {answer,...metadata} = current;
  Object.assign(notice,metadata,{read_at_ms:Date.now()});
  renderNotifications();
  if (current.kind === "completed" && answer) {
    const dialog = document.createElement("dialog");
    const body = make("div","message-body");
    dialog.append(make("h3","",current.result_title || "本轮结果"),body);
    renderMarkdown(body,answer,current.task_id);
    if(current.truncated)dialog.append(make("p","muted-copy","仅显示前 256 KiB"));
    const close=make("button","text-button","关闭");
    const go=make("button","secondary-button","进入会话");
    close.onclick=()=>dialog.close();
    go.onclick=async()=>{dialog.close();await selectTask(current.task_id,false);$("notifications-dialog").close();};
    dialog.append(close,go);
    document.body.append(dialog);
    dialog.onclose=()=>dialog.remove();
    dialog.showModal();
    return;
  }
  if (notice.kind.startsWith("hook_")) {
    $("notification-state").textContent = notice.observation ? "只读 · 最新信号 " + JSON.stringify(notice.observation) : "此观察记录已过期。";
    return;
  }
  if (notice.kind === "native_permission") {
    const promptPath = `/v1/permissions/${encodeURIComponent(notice.id)}`;
    const p = await api(promptPath);
    const dialog = document.createElement("dialog");
    const result = make("p","muted-copy","");
    dialog.append(make("h3","",p.provider+" · "+p.tool),make("pre","file-preview",p.session_id+"\n"+p.cwd+"\n"+JSON.stringify(p.input,null,2)),result);
    const close = make("button","text-button","关闭");
    close.onclick=()=>dialog.close();
    dialog.append(close);
    const command_id=Array.from(crypto.getRandomValues(new Uint8Array(16)),b=>b.toString(16).padStart(2,"0")).join("");
    if(state.identity.control) for(const allow of [false,true]){
      const button=make("button","secondary-button",allow?"仅允许本次":"拒绝");
      button.onclick=async()=>{
        dialog.querySelectorAll(".secondary-button").forEach(b=>b.disabled=true);
        try { await api(promptPath,{command_id,allow}); result.textContent="电脑已接受决定，请在原生终端查看执行结果。"; }
        catch(e){result.textContent=e.message; if(e.code!=="prompt_closed")button.disabled=false;}
      };
      dialog.append(button);
    }
    document.body.append(dialog);
    dialog.onclose=()=>dialog.remove();
    dialog.showModal();
    return;
  }
  if(notice.kind==="attention" && notice.status!=="open"){
    $("notification-state").textContent="此请求已处理或已失效。";
    return;
  }
  await selectTask(notice.task_id,false);
  $("notifications-dialog").close();
}
function renderNotifications() {
  $("notification-count").textContent = state.notificationUnread; $("open-notifications").classList.toggle("has-items", state.notificationUnread > 0);
  $("notification-list").replaceChildren(...(state.notifications.length ? state.notifications.map(notice => {
    const card = make("button", `management-row notice-row${notice.read_at_ms ? "" : " unread"}`); card.type = "button";
    card.append(make("strong", "", notice.result_title || notificationTitle(notice)), make("span", "", notice.summary || state.tasks.find(task => task.id === notice.task_id)?.title || "查看原生会话"), make("small", "", `${new Date(notice.created_at_ms).toLocaleString()} · ${notice.status === "open" ? "查看当前请求" : "查看当前结果"}`));
    card.addEventListener("click", async () => {
      try { await openNotice(notice); }
      catch (error) { $("notification-state").textContent = error.message; }
    }); return card;
  }) : [make("p", "muted-copy", "暂时没有通知。新请求和回合结果会出现在这里。") ]));
  $("more-notifications").hidden = !state.notificationNext;
}
function receiveNotification(notice, live = false) {
  const index = state.notifications.findIndex(item => item.id === notice.id), seen = state.notificationSeen.has(notice.id);
  if (index < 0) { state.notifications.unshift(notice); if (!notice.read_at_ms) state.notificationUnread++; } else state.notifications[index] = notice;
  state.notifications = state.notifications.slice(0, 128); state.notificationSeen.add(notice.id);
  if (state.notificationSeen.size > 256) state.notificationSeen.delete(state.notificationSeen.values().next().value);
  renderNotifications();
  const enabled = notice.status === "open" ? state.preferences.notify_waiting : !["obsolete","resolved"].includes(notice.status) && state.preferences.notify_finished;
  if (live && !seen && enabled && notice.read_at_ms == null && document.hidden && "Notification" in window && Notification.permission === "granted") {
    const sound = notice.notify_sound ?? state.preferences.notify_sound ?? true;
    let notification;
    try {
      notification = new Notification(`Rove · ${notice.result_title || notificationTitle(notice)}`, {
        body: notice.summary || "打开工作台查看最新状态。",
        tag: `rove:${notice.route || notice.id}`,
        silent: !sound,
        renotify: false,
      });
    } catch {
      $("browser-notification-state").textContent = "此浏览器无法显示系统通知";
      return;
    }
    notification.onclick = () => { window.focus(); if (!$("notifications-dialog").open) $("notifications-dialog").showModal(); openNotice(notice).catch(e=>$("notification-state").textContent=e.message); notification.close(); };
  }
}
async function loadNotifications(append = false) {
  const page = await api(`/v1/notifications${append && state.notificationNext ? `?${new URLSearchParams({ cursor: state.notificationNext })}` : ""}`);
  if (!append) state.notifications = [];
  for (const notice of page.items) { const index = state.notifications.findIndex(item => item.id === notice.id); if (index < 0) state.notifications.push(notice); else state.notifications[index] = notice; state.notificationSeen.add(notice.id); }
  state.notifications = state.notifications.slice(-128); state.notificationNext = page.next_cursor;
  while (state.notificationSeen.size > 256) state.notificationSeen.delete(state.notificationSeen.values().next().value);
  state.notificationUnread = page.unread_count ?? state.notifications.filter(notice => !notice.read_at_ms).length; renderNotifications();
}
$("open-notifications").addEventListener("click", () => { $("notifications-dialog").showModal(); loadNotifications().catch(error => { $("notification-state").textContent = error.message; }); });
$("more-notifications").addEventListener("click", () => loadNotifications(true).catch(showError));

async function loadSettings() {
  $("settings-state").textContent = "正在读取设置…";
  try {
    const settings = await api("/v1/settings"); state.preferences = settings.notifications;
    $("notify-waiting").checked = state.preferences.notify_waiting; $("notify-finished").checked = state.preferences.notify_finished;
    $("notify-sound").checked = state.preferences.notify_sound !== false;
    for (const input of $("notification-preferences").elements) input.disabled = !state.identity.admin;
    $("workspace-settings").hidden = $("device-settings").hidden = !state.identity.admin;
    $("diagnostic-values").replaceChildren();
    for (const [label, value] of [["设备权限", state.identity.admin ? "电脑管理员" : state.identity.control ? "查看并操作" : "仅查看"], ["执行引擎", $("engine-label").textContent], ["运行环境", settings.platform], ["当前会话窗口", settings.limits.task_window], ["每会话正文上限", `${settings.limits.text_bytes / 1024} KiB`], ["历史每页", `${settings.limits.history_items} 项`]]) $("diagnostic-values").append(make("dt", "", label), make("dd", "", value));
    if (state.identity.admin) {
      const devices = await api("/v1/devices");
      $("device-list").replaceChildren(...(devices.items.length ? devices.items.map(device => {
        const row = make("div", "management-card"); row.append(make("strong", "", device.name), make("p", "muted-copy", `${device.scope === "read" ? "仅查看" : "查看并操作"} · ${device.revoked_at_ms ? "已撤销" : "已授权"}`));
        if (!device.revoked_at_ms) { const revoke = make("button", "text-button", "撤销授权"); revoke.type = "button"; revoke.addEventListener("click", async () => { revoke.disabled = true; try { await api(`/v1/devices/${encodeURIComponent(device.id)}/revoke`, {}); await loadSettings(); $("settings-state").textContent = "设备已撤销，其现有连接已关闭。"; } catch (error) { $("settings-state").textContent = error.message; revoke.disabled = false; } }); row.append(revoke); } return row;
      }) : [make("p", "muted-copy", "还没有独立授权的设备。") ]));
      $("workspace-list").replaceChildren(...state.workspaces.map((workspace, index) => {
        const row = make("div", "management-card"); row.append(make("strong", "", workspace.name), make("p", "muted-copy", workspace.path));
        if (index > 1) { const remove = make("button", "text-button", "移除入口"); remove.type = "button"; remove.addEventListener("click", async () => { try { await api("/v1/workspaces", { name: "", path: workspace.path, remove: true }); await load(); await loadSettings(); } catch (error) { $("settings-state").textContent = error.message; } }); row.append(remove); } return row;
      }));
    }
    $("browser-notification-state").textContent = "Notification" in window ? `浏览器权限：${({ granted: "已允许", denied: "已拒绝，可在浏览器设置中修改", default: "尚未选择" })[Notification.permission]}。页面连接期间可显示提醒。` : "当前浏览器不支持通知。";
    $("settings-state").textContent = "设置已加载。";
  } catch (error) { $("settings-state").textContent = error.message; }
}
$("open-settings").addEventListener("click", () => { $("settings-dialog").showModal(); loadSettings(); });
$("refresh-settings").addEventListener("click", () => load().then(loadSettings).catch(showError));
$("workspace-form").addEventListener("submit", async event => { event.preventDefault(); try { await api("/v1/workspaces", { name: $("workspace-name").value.trim(), path: $("workspace-directory").value.trim() }); await load(); await loadSettings(); $("workspace-form").reset(); $("settings-state").textContent = "工作区已保存，可用于新建任务。"; } catch (error) { $("settings-state").textContent = error.message; } });
let ticketTimer, ticketGeneration = 0;
function clearTicket() {
  ticketGeneration++;
  clearTimeout(ticketTimer);
  $("issued-ticket").value = "";
  $("ticket-qr").width = 0;
  $("ticket-qr").hidden = $("ticket-result").hidden = true;
}
function pairingHelp() {
  clearTicket();
  const address = $("ticket-endpoint").value.trim();
  $("ticket-help").textContent = !address ? "仅生成手动票据。" :
    /^https?:\/\/(localhost|127\.0\.0\.1|\[::1\])([:/]|$)/i.test(address)
      ? "回环地址只适用于本机或已转发端口的模拟器。"
      : "请核对手机能访问的 HTTPS 地址。";
}
$("ticket-endpoint").value = location.origin;
pairingHelp();
$("ticket-endpoint").addEventListener("input", pairingHelp);
$("ticket-scope").addEventListener("change", pairingHelp);
$("settings-dialog").addEventListener("close", pairingHelp);
$("ticket-form").addEventListener("submit", async event => {
  event.preventDefault();
  clearTicket();
  const generation = ticketGeneration;
  const endpoint = $("ticket-endpoint").value.trim();
  const scope = $("ticket-scope").value;
  try {
    const ticket = await api("/v1/pairing/tickets", {scope, ...(endpoint ? {endpoint} : {})});
    if (generation !== ticketGeneration) return;
    if (ticket.qr_rows) {
      const canvas = $("ticket-qr");
      const space = Math.min(376, $("ticket-form").clientWidth);
      const scale = Math.max(1, Math.floor(space / (ticket.qr_rows.length + 8)));
      canvas.width = canvas.height = (ticket.qr_rows.length + 8) * scale;
      const paint = canvas.getContext("2d");
      paint.fillStyle = "#fff"; paint.fillRect(0, 0, canvas.width, canvas.height);
      paint.fillStyle = "#000";
      ticket.qr_rows.forEach((row, y) => {
        for (let x = 0; x < row.length; x++)
          if (row[x] === "1") paint.fillRect((x + 4) * scale, (y + 4) * scale, scale, scale);
      });
      canvas.hidden = false;
    }
    $("issued-ticket").value = ticket.ticket;
    $("ticket-expiry").textContent = `单次使用，有效至 ${new Date(ticket.expires_at_ms).toLocaleTimeString()}。`;
    $("ticket-result").hidden = false;
    $("ticket-result").scrollIntoView({block:"nearest"});
    $("ticket-help").textContent = scope === "read" ? "仅查看" : "查看并操作，包括审批";
    ticketTimer = setTimeout(() => {
      clearTicket();
      $("ticket-help").textContent = "配对码已过期，请重新生成。";
    }, Math.max(0, ticket.expires_at_ms - Date.now()));
  } catch (error) {
    if (generation === ticketGeneration) $("ticket-help").textContent = error.message;
  }
});
$("copy-ticket").addEventListener("click", async () => { try { await navigator.clipboard.writeText($("issued-ticket").value); $("settings-state").textContent = "票据已复制。"; } catch { $("issued-ticket").select(); $("settings-state").textContent = "请复制已选中的票据。"; } });
$("pair-form").addEventListener("submit", async event => { event.preventDefault(); const button = $("pair-form").querySelector("button"); button.disabled = true; try { const paired = await api("/v1/pairing/exchange", { ticket: $("pair-ticket").value.trim(), name: $("pair-name").value.trim() }); $("pair-ticket").value = ""; $("access-key").value = paired.token; $("login-form").requestSubmit(); } catch (error) { $("pair-error").textContent = error.message; } finally { button.disabled = false; } });
$("notification-preferences").addEventListener("submit", async event => {
  event.preventDefault();
  try {
    const result = await api("/v1/settings", {
      notify_waiting: $("notify-waiting").checked,
      notify_finished: $("notify-finished").checked,
      notify_sound: $("notify-sound").checked,
    });
    state.preferences = result.notifications;
    $("settings-state").textContent = "通知偏好已保存。";
  } catch (error) { $("settings-state").textContent = error.message; }
});
$("enable-browser-notifications").addEventListener("click", async () => { if (!("Notification" in window)) return; await Notification.requestPermission(); loadSettings(); });
