"use strict";
const fileDrafts = new Map();
const inputParts = new Map();
let partsKey = "", focusedInput = null, uploadCreateAttempt = null;
function composerHasInput() { return Boolean($("prompt").value.trim() || (inputParts.get(state.selected) || []).some(part => part.type === "text" ? part.text.trim() : (fileDrafts.get(state.selected) || []).some(file => file.id === part.file_id && file.state === "ready"))); }
function orderedInput(id) {
  const files = fileDrafts.get(id) || [];
  if (files.some(file => file.state !== "ready")) throw new Error("请等待附件上传完成，或移除失败的附件。");
  const result = (inputParts.get(id) || []).map(part => part.type === "text" ? { type: "text", text: part.text } : { type: part.type, file_id: part.file_id });
  if ($("prompt").value.trim()) result.push({ type: "text", text: $("prompt").value });
  if (encoder.encode(result.filter(part => part.type === "text").map(part => part.text).join("")).length > 8192 || result.length > 16) throw new Error("每条消息最多8 KiB文字、16个分段与4个附件。");
  return result;
}
function clearInputParts(id) { inputParts.delete(id); partsKey = ""; renderInputParts(); }
function compactInputParts(id) {
  const parts = [];
  for (const part of inputParts.get(id) || []) {
    const previous = parts.at(-1);
    if (previous?.type === "text" && part.type === "text") previous.text += part.text;
    else parts.push(part);
  }
  if (parts.every(part => part.type === "text")) {
    const prefix = parts.map(part => part.text).join("");
    if (id === state.selected) $("prompt").value = prefix + $("prompt").value;
    else state.draft.set(id, prefix + (state.draft.get(id) || ""));
    inputParts.delete(id);
  } else inputParts.set(id, parts);
}
function insertInputFile(file, image) {
  const id = file.task_id, parts = inputParts.get(id) || [];
  let field = focusedInput?.task === id && focusedInput.element.isConnected ? focusedInput.element : $("prompt");
  const index = field === $("prompt") ? parts.length : parts.findIndex(part => part.id === focusedInput.id);
  if (index < 0) field = $("prompt");
  const at = field.selectionStart ?? field.value.length, end = field.selectionEnd ?? at;
  const before = field.value.slice(0, at), after = field.value.slice(end);
  const additions = [...(before ? [{ id: uuid(), type: "text", text: before }] : []), { id: uuid(), type: image ? "image" : "file", file_id: file.id }];
  if (field === $("prompt")) { parts.push(...additions); field.value = after; field.setSelectionRange(0, 0); }
  else parts.splice(index, 1, ...additions, ...(after ? [{ id: uuid(), type: "text", text: after }] : []));
  inputParts.set(id, parts); focusedInput = null; partsKey = ""; renderInputParts(); stashDraft();
}
function renderInputParts() {
  const parts = inputParts.get(state.selected) || [], key = JSON.stringify([state.selected, parts.map(part => [part.id, part.type, part.file_id, (fileDrafts.get(state.selected) || []).find(file => file.id === part.file_id)?.state])]);
  if (key !== partsKey) {
    partsKey = key; releaseMedia($("input-parts"));
    $("input-parts").replaceChildren(...parts.map(part => {
      if (part.type === "text") { const input = make("textarea", "input-text-part"); input.value = part.text; input.rows = 2; input.maxLength = 8192; input.setAttribute("aria-label", "图片之间的文字"); input.addEventListener("focus", () => { focusedInput = { task: state.selected, id: part.id, element: input }; }); input.addEventListener("input", () => { part.text = input.value; controls(); }); return input; }
      const file = (fileDrafts.get(state.selected) || []).find(file => file.id === part.file_id), row = make("div", "input-file-part");
      row.append(part.type === "image" && file?.state === "ready" ? imageNode(`artifact:${part.file_id}`, state.selected, file.name) : make("p", "", `${file?.name || "附件"}${file?.state === "ready" ? "" : " · 等待上传完成"}`)); return row;
    }));
  }
  for (const field of $("input-parts").querySelectorAll("textarea")) field.disabled = state.sending;
}
$("prompt").addEventListener("focus", () => { focusedInput = null; });
let uploadBusy = false, uploadCancel = null, fileDirectory = "", timelineCursor = null, revertTurn = null, historyOperation = null;
function selectedAttachments(id) { return (fileDrafts.get(id) || []).filter(file => file.state === "ready").map(file => file.id); }
function sentAttachments(id, ids) { const remaining = (fileDrafts.get(id) || []).filter(file => !ids.includes(file.id)); if (remaining.length) fileDrafts.set(id, remaining); else fileDrafts.delete(id); inputParts.set(id, (inputParts.get(id) || []).filter(part => !ids.includes(part.file_id))); renderAttachments(); }
function renderAttachments() {
  renderInputParts();
  $("attach-file").disabled = uploadBusy || state.sending || !state.identity.control || !state.connected || state.archiveView || state.task?.status === "offline";
  $("open-files").disabled = !state.task || state.sending;
  $("open-timeline").disabled = !state.task || !state.capabilities.history || state.sending;
  $("attachment-list").replaceChildren(...(fileDrafts.get(state.selected) || []).map(file => {
    const row = make("div", "attachment-chip"); row.append(make("span", "", `${file.name} · ${file.state === "ready" ? "可发送" : file.state === "failed" ? "上传失败，可重新选择" : `${Math.round(100 * (file.received || 0) / (file.size || 1))}%`}`));
    const remove = make("button", "text-button", file.state === "uploading" ? "取消" : "移除"); remove.type = "button";
    remove.disabled = state.sending; remove.addEventListener("click", async () => {
      if (file.state === "uploading") uploadCancel?.abort();
      try { if (file.id) await api(`/v1/files/${file.id}/cancel`, {}); fileDrafts.set(file.task_id, (fileDrafts.get(file.task_id) || []).filter(item => item !== file)); inputParts.set(file.task_id, (inputParts.get(file.task_id) || []).filter(part => part.file_id !== file.id)); compactInputParts(file.task_id); renderAttachments(); controls(); }
      catch (error) { showError(error); }
    }); row.append(remove); return row;
  }));
}
$("attach-file").addEventListener("click", () => $("attachment-input").click());
$("attachment-input").addEventListener("change", () => { const chosen = [...$("attachment-input").files]; $("attachment-input").value = ""; uploadAttachments(chosen); });
async function uploadAttachments(chosen) {
  if (!chosen.length || uploadBusy || !state.identity.control) return;
  if (!state.connected || state.archiveView || state.task?.status === "offline" || state.sending) { showError(new Error("请连接可操作的会话后再添加附件。")); return; }
  if (!fileDrafts.has(state.selected) && fileDrafts.size >= 32) { showError(new Error("最多保留32个会话的待发送附件，请先发送或移除附件。")); return; }
  if (chosen.some(file => file.size > 10 * 1024 * 1024) || chosen.length + (fileDrafts.get(state.selected)?.length || 0) > 4) { showError(new Error("每次最多4个附件，每个文件不超过10 MiB。")); return; }
  uploadBusy = true; controls();
  try {
    if (!state.task) {
      const text = $("prompt").value, settings = { workspace_id: $("workspace").value, ...($("model").value ? { model: $("model").value } : {}) }, key = JSON.stringify(settings);
      if (uploadCreateAttempt?.key !== key) uploadCreateAttempt = { key, body: { command_id: uuid(), ...settings } };
      const receipt = await api("/v1/tasks", uploadCreateAttempt.body); await load(); await selectTask(receipt.task_id, false, true); $("prompt").value = text; uploadCreateAttempt = null;
    }
    const task = state.selected;
    for (const source of chosen) {
      const record = await api(`/v1/tasks/${encodeURIComponent(task)}/uploads`, { name: source.name, size: source.size });
      const files = fileDrafts.get(task) || []; files.push(record); fileDrafts.set(task, files);
      insertInputFile(record, /^image\/(png|jpeg|gif|webp)$/.test(source.type));
      uploadCancel = new AbortController(); renderAttachments();
      try {
        do {
          const data = await source.slice(record.received, record.received + 65536).arrayBuffer(); let response;
          for (let attempt = 0; attempt < 3; attempt++) {
            try { response = await fetch(`/v1/files/${record.id}/chunks?offset=${record.received}`, { method: "PUT", credentials: "omit", headers: { Authorization: `Bearer ${state.token}`, "Content-Type": "application/octet-stream" }, body: data, signal: uploadCancel.signal }); if (response.status !== 503) break; }
            catch (error) { if (uploadCancel.signal.aborted || attempt === 2) throw error; }
            await new Promise(resolve => setTimeout(resolve, 250 * (attempt + 1)));
          }
          const result = await response.json(); if (!response.ok) throw new Error(result.message || "上传失败"); Object.assign(record, result); renderAttachments();
        } while (record.state !== "ready");
      } catch (error) { record.state = "failed"; if (error.name !== "AbortError") throw error; }
    }
    partsKey = ""; operationResult("附件已上传。图片和文字按输入区中的先后顺序发送。");
  } catch (error) { showError(error); }
  finally { uploadBusy = false; uploadCancel = null; controls(); }
}
$("composer").addEventListener("paste", event => { const files = [...(event.clipboardData?.files || [])]; if (files.length) { event.preventDefault(); uploadAttachments(files); } });
$("composer").addEventListener("dragover", event => { if ([...(event.dataTransfer?.types || [])].includes("Files")) event.preventDefault(); });
$("composer").addEventListener("drop", event => { const files = [...(event.dataTransfer?.files || [])]; if (files.length) { event.preventDefault(); uploadAttachments(files); } });
async function downloadFile(file, preview = false) {
  const response = await fetch(`/v1/files/${file.id}/content`, { headers: { Authorization: `Bearer ${state.token}` }, credentials: "omit", cache: "no-store" });
  if (!response.ok) throw new Error((await response.json()).message);
  const blob = await response.blob();
  if (preview) { if (blob.size > 256 * 1024) throw new Error("文本预览上限256 KiB，请下载查看完整文件。"); try { $("file-preview").textContent = new TextDecoder("utf-8", { fatal: true }).decode(await blob.arrayBuffer()); } catch { $("file-preview").textContent = "此文件无法作为 UTF-8 文本预览，已导出为固定产物，请使用下载按钮查看。"; } $("file-preview").hidden = false; return; }
  const url = URL.createObjectURL(blob), link = make("a"); link.href = url; link.download = file.name; link.click(); setTimeout(() => URL.revokeObjectURL(url), 1000);
}
async function loadFiles(path = fileDirectory) {
  const task = state.task; if (!task) return; $("files-state").textContent = "正在读取文件…";
  try {
    const [directory, artifacts] = await Promise.all([api(`/v1/tasks/${encodeURIComponent(task.id)}/files?${new URLSearchParams({ path })}`), api(`/v1/tasks/${encodeURIComponent(task.id)}/artifacts`)]);
    fileDirectory = directory.path; $("files-path").textContent = `${task.workspace.path}/${path}`; $("files-parent").disabled = !path;
    $("workspace-files").replaceChildren(...directory.items.map(entry => {
      const row = make("div", "management-card file-row"), target = [path, entry.name].filter(Boolean).join("/");
      const button = make("button", "text-button", `${entry.directory ? "目录" : "文件"} · ${entry.name}`); button.type = "button";
      button.addEventListener("click", async () => { try { if (entry.directory) await loadFiles(target); else { if (!state.identity.control) throw new Error("请使用有操作权限的设备导出工作区文件。"); const file = await api(`/v1/tasks/${encodeURIComponent(task.id)}/artifacts/export`, { path: target }); await downloadFile(file, file.size <= 256 * 1024); await loadFiles(path); } } catch (error) { $("files-state").textContent = error.message; } });
      row.append(button, make("small", "muted-copy", entry.directory ? "" : `${entry.size} B`)); return row;
    }));
    $("artifact-files").replaceChildren(...artifacts.items.map(file => {
      const row = make("div", "management-card file-row"); row.append(make("span", "", `${file.name} · ${file.state === "ready" ? `${file.size} B` : "上传中"}`));
      if (file.state === "ready") { const download = make("button", "text-button", "下载"); download.type = "button"; download.addEventListener("click", () => downloadFile(file).catch(error => { $("files-state").textContent = error.message; })); row.append(download); }
      if(state.identity.control && file.owner===(state.identity.admin?"administrator":state.identity.id)){const remove=make("button","text-button","移除未引用文件");remove.type="button";remove.addEventListener("click",async()=>{remove.disabled=true;try{await api(`/v1/files/${file.id}/cancel`,{});sentAttachments(task.id,[file.id]);await loadFiles(path);}catch(error){$("files-state").textContent=error.code==="session_not_found"?"此文件已被任务引用或已被移除，不能取消。":error.message;remove.disabled=false;}});row.append(remove);}return row;
    })); $("files-state").textContent = directory.truncated ? "此目录仅显示前512项，请进入子目录。" : "文件已加载。点击文件可导出并预览；产物下载使用固定快照。";
  } catch (error) { $("files-state").textContent = error.message; }
}
$("open-files").addEventListener("click", () => { $("file-preview").hidden = true; $("files-dialog").showModal(); loadFiles(""); });
$("files-refresh").addEventListener("click", () => loadFiles());
$("files-parent").addEventListener("click", () => loadFiles(fileDirectory.split("/").slice(0, -1).join("/")));
async function loadTurns(append = false) {
  try {
    const page = await api(`/v1/tasks/${encodeURIComponent(state.selected)}/turns${append && timelineCursor ? `?${new URLSearchParams({ cursor: timelineCursor })}` : ""}`);
    if (!append) $("timeline-list").replaceChildren(); timelineCursor = page.nextCursor; $("timeline-more").hidden = !timelineCursor;
    for (const turn of page.data || []) {
      const row = make("div", "management-card"); row.append(make("strong", "", `回合 ${turn.id}`), make("p", "muted-copy", turn.status));
      const revert = make("button", "text-button", "回退到此回合之前"); revert.type = "button"; revert.disabled = !state.identity.control || state.archiveView || ["offline", "running", "starting"].includes(state.task.status);
      revert.addEventListener("click", () => { revertTurn = turn.id; historyOperation = null; $("revert-understood").checked = false; $("revert-submit").disabled = true; $("revert-target").textContent = `将移除 ${turn.id} 及之后的对话。工作区文件保持当前状态。`; $("revert-confirm").hidden = false; }); row.append(revert); $("timeline-list").append(row);
    }
    while ($("timeline-list").children.length > 96) $("timeline-list").firstChild.remove();
    $("timeline-state").textContent = "原生回合列表已加载。";
  } catch (error) { $("timeline-state").textContent = error.message; }
}
async function changeHistory(kind) {
  const task = state.task; if (!task || state.sending) return;
  const key=JSON.stringify([kind,task.id,kind==="revert"?revertTurn:null]);
  if (historyOperation?.key!==key) historyOperation = { key, path: `/v1/tasks/${encodeURIComponent(task.id)}/manage/${kind}`, body: { command_id: uuid(), runtime_epoch: task.runtime_epoch, history_generation: task.history_generation || "", ...(kind === "revert" ? { turn_id: revertTurn } : {}) } };
  state.sending = true; controls(); $("timeline-state").textContent = "正在提交原生操作…";
  try { const receipt = await api(historyOperation.path, historyOperation.body); historyOperation = null; $("timeline-dialog").close(); await load(); await selectTask(receipt.task_id, false); operationResult(kind === "fork" ? "已创建独立的原生分支会话。" : "对话历史已回退，工作区文件未回退。"); }
  catch (error) { $("timeline-state").textContent = error.message; }
  finally { state.sending = false; controls(); }
}
$("open-timeline").addEventListener("click", () => { historyOperation = null; $("revert-confirm").hidden = true; $("fork-task").disabled = !state.identity.control || ["running", "starting"].includes(state.task.status); $("timeline-dialog").showModal(); loadTurns(); });
$("timeline-more").addEventListener("click", () => loadTurns(true));
$("fork-task").addEventListener("click", () => changeHistory("fork"));
$("revert-understood").addEventListener("change", () => { $("revert-submit").disabled = !$("revert-understood").checked; });
$("revert-submit").addEventListener("click", () => changeHistory("revert"));
