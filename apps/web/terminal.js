"use strict";
const terminalClient = { client: uuid(), id: null, ws: null, term: null, token: "", lease: {}, epoch: "", cursor: 0n, pending: [], bytes: 0, sending: false, streamBytes: 0, profiles: [], items: [], records: [] };
function terminalStatus(text) { $("terminal-state").textContent = text; }
function applyTerminalLease(next){if(next.epoch!==terminalClient.epoch || next.generation<(terminalClient.lease.generation||0))return false;const old=terminalClient.lease;if(next.generation===old.generation)next={...next,input_sequence:Math.max(next.input_sequence||0,old.input_sequence||0),size_version:Math.max(next.size_version||0,old.size_version||0)};terminalClient.lease=next;return true;}
function terminalControls() {
  const live = terminalClient.ws?.readyState === WebSocket.OPEN && terminalClient.epoch;
  const owns = live && terminalClient.token && terminalClient.lease.owner === terminalClient.client;
  $("terminal-acquire").disabled = !live || !state.identity.control || !!owns;
  $("terminal-takeover").hidden = !state.identity.admin || !live || !terminalClient.lease.owner || !!owns;
  for (const id of ["terminal-release", "terminal-fit"]) $(id).disabled = !owns;
  $("terminal-stop").disabled = !owns || !terminalClient.id?.startsWith("own:");
  $("terminal-reconnect").disabled = !terminalClient.id;
  for (const button of $("terminal-keys").querySelectorAll("button")) button.disabled = !owns;
  $("terminal-create").querySelector("button").disabled = !state.identity.control;
  if (terminalClient.term) terminalClient.term.options.disableStdin = !owns;
}
async function terminalOperation(kind, extra = {}) {
  const target = terminalClient.id;
  const response = await api(`/v1/terminals/${encodeURIComponent(target)}/actions/${kind}`, { client_id: terminalClient.client, lease_token: terminalClient.token, generation: terminalClient.lease.generation, ...extra });
  if (target === terminalClient.id && response.lease) applyTerminalLease(response.lease);
  if (response.status && response.status !== "native_accepted") throw new Error(response.message || `操作状态：${response.status}。未自动重发，请先查看终端。`);
  return response;
}
async function terminalRelease() {
  if (!terminalClient.token) return;
  const operation=terminalOperation("release");terminalClient.token="";terminalClient.pending=[];terminalClient.bytes=0;
  try { await operation; } catch (_) { /* A disconnected lease expires on the server. */ }
  terminalControls();
}
function terminalDisconnect() {
  if (terminalClient.ws) { terminalClient.ws.onclose = null; terminalClient.ws.close(); terminalClient.ws = null; }
  terminalClient.epoch = ""; terminalClient.pending = []; terminalClient.bytes = 0;
  terminalClient.term?.dispose(); terminalClient.term = null; $("terminal-screen").replaceChildren(); terminalControls();
}
function clearTerminalIdentity() { terminalClient.opening=(terminalClient.opening||0)+1; terminalDisconnect(); terminalClient.id = null; terminalClient.token = ""; terminalClient.lease = {}; terminalClient.records = []; terminalClient.items = []; terminalClient.launchAttempt=null; }
function inputTerminal(text) {
  if (!terminalClient.token || !terminalClient.epoch) return;
  const data = encoder.encode(text);
  if (data.length > 4096 || terminalClient.bytes + data.length > 8192 || terminalClient.pending.length >= 64) { terminalStatus("输入队列已满，后续输入未发送。请等待回执后重试。 "); return; }
  terminalClient.pending.push({ data, id: terminalClient.id, epoch: terminalClient.epoch }); terminalClient.bytes += data.length;
  if (!terminalClient.sending && !terminalClient.sendTimer) terminalClient.sendTimer=setTimeout(()=>{terminalClient.sendTimer=null;drainTerminalInput();},20);
}
async function drainTerminalInput() {
  if (terminalClient.sending) return;
  terminalClient.sending = true;
  let active=null;
  try {
    while (terminalClient.pending.length) {
      const queued = terminalClient.pending.shift(); let bytes = queued.data; terminalClient.bytes -= bytes.length;
      if (queued.id !== terminalClient.id || queued.epoch !== terminalClient.epoch) continue;
      if(!terminalClient.token)break;
      active=queued;
      while(terminalClient.pending.length && terminalClient.pending[0].id===queued.id && terminalClient.pending[0].epoch===queued.epoch && bytes.length+terminalClient.pending[0].data.length<=4096){const next=terminalClient.pending.shift().data,merged=new Uint8Array(bytes.length+next.length);merged.set(bytes);merged.set(next,bytes.length);bytes=merged;terminalClient.bytes-=next.length;}
      const data = btoa(String.fromCharCode(...bytes));
      const sequence=(terminalClient.lease.input_sequence||0)+1,generation=terminalClient.lease.generation,epoch=terminalClient.epoch;
      await terminalOperation("input", { command_id: `t-${epoch}-${generation}-${sequence}`, sequence, data });
      if(terminalClient.epoch===epoch && terminalClient.lease.generation===generation)terminalClient.lease.input_sequence=Math.max(terminalClient.lease.input_sequence||0,sequence);
    }
  } catch (error) { if(active?.id===terminalClient.id && active?.epoch===terminalClient.epoch){terminalClient.pending = []; terminalClient.bytes = 0; terminalClient.token = ""; terminalStatus(`${error.message} 输入未自动重发，请检查原生画面。`);} }
  finally { terminalClient.sending = false; terminalControls(); if(terminalClient.pending.length && terminalClient.token)drainTerminalInput(); }
}
function writeTerminal(data) {
  const bytes = Uint8Array.from(atob(data), character => character.charCodeAt(0));
  terminalClient.streamBytes += bytes.length;
  if (terminalClient.streamBytes > 512 * 1024) { terminalClient.ws?.close(); terminalStatus("渲染跟不上输出，已断开观看。请重新连接获取当前画面。"); return; }
  const term = terminalClient.term;
  term?.write(bytes, () => { if (term === terminalClient.term) terminalClient.streamBytes -= bytes.length; });
}
async function openTerminal(id) {
  const opening=terminalClient.opening=(terminalClient.opening||0)+1;await terminalRelease();if(opening!==terminalClient.opening || !state.token)return;terminalDisconnect(); terminalClient.id = id; terminalClient.cursor = 0n; terminalClient.streamBytes = 0;
  $("terminal-paste-panel").hidden = true; $("terminal-stop-panel").hidden = true;
  const term = new Terminal({ cols: 120, rows: 32, scrollback: 1500, fontSize: 14, fontFamily: '"Cascadia Code", "DejaVu Sans Mono", monospace', cursorBlink: true, disableStdin: true, allowProposedApi: false, theme: { background: "#112032", foreground: "#e4edf9", cursor: "#8ec4ff" } });
  terminalClient.term = term; term.open($("terminal-screen"));
  term.onData(inputTerminal);
  $("terminal-screen").addEventListener("paste", confirmTerminalPaste, { capture: true, once: false });
  terminalStatus("连接原生终端…");
  const ws = new WebSocket(`${location.protocol === "https:" ? "wss:" : "ws:"}//${location.host}/v1/terminals/${encodeURIComponent(id)}/events`); terminalClient.ws = ws;
  ws.onopen = () => ws.send(JSON.stringify({ type: "authenticate", token: state.token }));
  ws.onmessage = event => {
    if (ws !== terminalClient.ws) return;
    try {
      const frame = JSON.parse(event.data);
      if (frame.type === "terminal_snapshot") { terminalClient.epoch = frame.epoch; terminalClient.cursor = BigInt(frame.cursor); terminalClient.lease = frame.lease; term.resize(frame.cols,frame.rows); term.reset(); writeTerminal(frame.data); terminalStatus("已接回原生画面。取得输入控制后可以直接操作。"); }
      else if (frame.type === "terminal_output") { if (frame.epoch !== terminalClient.epoch || BigInt(frame.cursor) !== terminalClient.cursor + 1n) throw new Error("终端输出出现缺口，请重新连接。"); terminalClient.cursor = BigInt(frame.cursor); writeTerminal(frame.data); }
      else if (frame.type === "terminal_lease") { if(applyTerminalLease(frame.lease) && frame.lease.owner !== terminalClient.client) terminalClient.token = ""; }
      else { terminalStatus(frame.message || "连接需要重新同步，请重新连接。"); ws.close(); }
      terminalControls();
    } catch (error) { terminalStatus(error.message); ws.close(); }
  };
  ws.onclose = () => { if (ws === terminalClient.ws) { terminalClient.epoch = ""; terminalClient.token = ""; terminalClient.pending = []; terminalClient.bytes = 0; terminalStatus("观看连接已断开。原生进程继续运行；重新连接后请重新取得输入控制。"); terminalControls(); } };
  terminalControls();
}
function confirmTerminalPaste(event) {
  event.preventDefault(); event.stopImmediatePropagation();
  if (!terminalClient.token) return;
  const text = event.clipboardData?.getData("text/plain") || "";
  if (encoder.encode(text).length > 4000 || /[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/.test(text)) { terminalStatus("粘贴限4000字节，不接受终端控制字符。"); return; }
  if (/[\r\n]/.test(text)) { $("terminal-paste").value = text; $("terminal-paste-panel").hidden = false; }
  else inputTerminal(`\x1b[200~${text}\x1b[201~`);
}
async function listTerminals() {
  try {
    const result = await api("/v1/terminals"); terminalClient.items = result.items; terminalClient.records = result.records;
    $("terminal-list").replaceChildren(...result.items.map(item => {
      const record = result.records.find(record => record.id === item.id);
      const button = make("button", "task-row", record?.name || item.name); button.type = "button";
      button.append(make("small", "", `${item.command} · ${item.managed ? "Rove 创建" : "已有 tmux"}${item.exited ? " · 已退出" : ""}`)); button.addEventListener("click", () => openTerminal(item.id).catch(error => terminalStatus(error.message))); return button;
    }));
    if (!result.items.length) $("terminal-list").append(make("p", "muted-copy", "没有可接入的 tmux 终端。可在下方启动一个。独立运行且没有原生接入端点的 CLI 无法直接变成同一个终端。"));
    for(const record of result.records.filter(record=>!result.items.some(item=>item.id===record.id))){const row=make("div","management-card");row.append(make("strong","",record.name),make("p","muted-copy","原生终端已不存在或当前无法确认。移除登记不会结束任何进程。"));if(state.identity.control){const remove=make("button","text-button","移除失效登记");remove.type="button";remove.addEventListener("click",async()=>{try{await api(`/v1/terminals/${encodeURIComponent(record.id)}/forget`,{});await listTerminals();}catch(error){terminalStatus(error.message);}});row.append(remove);}$("terminal-list").append(row);}
    $("terminal-profile").replaceChildren(...result.profiles.filter(profile => profile.installed).map(profile => { const option = make("option", "", ({ shell: "Shell", claude: "Claude Code", grok: "Grok", gemini: "Gemini CLI", codex: "Codex CLI" })[profile.id]); option.value = profile.id; return option; }));
    terminalControls();
  } catch (error) { terminalStatus(error.message); }
}
$("open-terminal").addEventListener("click", () => { $("terminal-dialog").showModal(); listTerminals(); });
$("terminal-dialog").addEventListener("close", async () => { const closing=terminalClient.opening=(terminalClient.opening||0)+1;await terminalRelease();if(closing===terminalClient.opening)terminalDisconnect(); });
$("terminal-refresh").addEventListener("click", listTerminals);
$("terminal-reconnect").addEventListener("click", () => openTerminal(terminalClient.id).catch(error => terminalStatus(error.message)));
$("terminal-create").addEventListener("submit", async event => {
  event.preventDefault(); $("terminal-create").querySelector("button").disabled = true;
  const settings={workspace_id:$("workspace").value,profile:$("terminal-profile").value,name:$("terminal-name").value},key=JSON.stringify(settings);
  const identityToken=state.token;
  if(terminalClient.launchAttempt?.key!==key)terminalClient.launchAttempt={key,body:{...settings,command_id:uuid()}};
  try { const result = await api("/v1/terminals", terminalClient.launchAttempt.body); if(identityToken!==state.token)return;terminalClient.launchAttempt=null; await listTerminals(); await openTerminal(result.id); }
  catch (error) { if(identityToken===state.token)terminalStatus(error.message); } finally { terminalControls(); }
});
async function acquireTerminal(take_over = false) {
  try { const target=terminalClient.id,result = await api(`/v1/terminals/${encodeURIComponent(target)}/lease`, { client_id: terminalClient.client, take_over }); if(target!==terminalClient.id || !applyTerminalLease(result.lease))return;terminalClient.token = result.token; terminalStatus("你已取得输入控制。租约自动续期，释放后其他页面可以接管。"); terminalControls(); terminalClient.term.focus(); }
  catch (error) { terminalStatus(error.message); }
}
$("terminal-acquire").addEventListener("click", () => acquireTerminal());
$("terminal-takeover").addEventListener("click", () => acquireTerminal(true));
$("terminal-release").addEventListener("click", terminalRelease);
$("terminal-fit").addEventListener("click", async () => {
  const term = terminalClient.term, screen = $("terminal-screen"), canvas = document.createElement("canvas"), context = canvas.getContext("2d"); context.font = `14px ${term.options.fontFamily}`;
  const cols = Math.max(20, Math.min(240, Math.floor((screen.clientWidth - 38) / context.measureText("W").width))), rows = Math.max(5, Math.min(100, Math.floor((screen.clientHeight - 24) / 17)));
  try { const version = terminalClient.lease.size_version; await terminalOperation("resize", { command_id: uuid(), cols, rows, size_version: version }); term.resize(cols, rows); terminalClient.lease.size_version = Math.max(terminalClient.lease.size_version, version + 1); }
  catch (error) { terminalStatus(error.message); }
});
for (const button of $("terminal-keys").querySelectorAll("button")) button.addEventListener("click", () => { inputTerminal(({ interrupt: "\x03", escape: "\x1b", tab: "\t", up: "\x1b[A", down: "\x1b[B", left: "\x1b[D", right: "\x1b[C" })[button.dataset.key]); terminalClient.term?.focus(); });
$("terminal-paste-cancel").addEventListener("click", () => { $("terminal-paste-panel").hidden = true; });
$("terminal-paste-send").addEventListener("click", () => { const text = $("terminal-paste").value; if (encoder.encode(text).length > 4000 || /[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/.test(text)) return terminalStatus("粘贴超过4000字节或含控制字符。"); inputTerminal(`\x1b[200~${text}\x1b[201~`); $("terminal-paste-panel").hidden = true; terminalClient.term?.focus(); });
$("terminal-stop").addEventListener("click", () => { $("terminal-stop-panel").hidden = false; });
$("terminal-stop-cancel").addEventListener("click", () => { $("terminal-stop-panel").hidden = true; });
$("terminal-stop-confirm").addEventListener("click", async () => { try { await terminalOperation("close", { command_id: uuid() }); terminalClient.token = ""; terminalDisconnect(); terminalClient.id = null; $("terminal-stop-panel").hidden = true; terminalStatus("此终端已结束。"); await listTerminals(); } catch (error) { terminalStatus(error.message); } });
setInterval(async () => { if (!terminalClient.token || !terminalClient.epoch || !state.token) return; try { await terminalOperation("renew"); } catch (error) { terminalClient.token = ""; terminalStatus(`输入租约已失效：${error.message}`); terminalControls(); } }, 10000);
