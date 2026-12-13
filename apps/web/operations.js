"use strict";
const operationsSection = make("section");
operationsSection.append(make("h3", "", "诊断与操作记录"));
const exportDiagnostics = make("button", "secondary-button", "导出本地诊断"), showAudit = make("button", "text-button", "查看操作记录"), moreAudit = make("button", "text-button", "更早的操作"), operationDetails = make("p", "muted-copy"), auditList = make("div", "management-list");
for (const button of [exportDiagnostics, showAudit, moreAudit]) button.type = "button";
moreAudit.hidden = true; let auditCursor = null;
operationsSection.append(exportDiagnostics, showAudit, operationDetails, auditList, moreAudit); $("settings-dialog").append(operationsSection);
const observationsSection=make("section"), observationsButton=make("button","secondary-button","刷新 Hook 观察信号"), observationsList=make("div","management-list");
observationsButton.type="button"; observationsSection.append(make("h3","","原生 Hook 观察"),make("p","muted-copy","这里显示原生 CLI 上报的只读信号。Stop 只表示一轮停止，不表示任务成功；操作原生界面请进入对应终端。"),observationsButton,observationsList); $("settings-dialog").append(observationsSection);
observationsButton.addEventListener("click",async()=>{try{const page=await api("/v1/observations");observationsList.replaceChildren(...page.items.map(item=>{const card=make("div","management-card");card.append(make("strong","",`${item.provider} · ${{session_start:"会话开始",permission_requested:"原生端需要权限",notification:"原生通知",turn_stopped:"一轮停止",failed:"失败信号",session_end:"会话退出"}[item.kind]}`),make("p","muted-copy",`${item.native_session_id}\n${new Date(item.received_at_ms).toLocaleString()} · 只读观察`),make("pre","file-preview",JSON.stringify(item.context,null,2)));return card;}));if(!page.items.length)observationsList.append(make("p","muted-copy","尚未登记 Hook。接入脚本与本机 socket 路径见运行说明。"));}catch(error){observationsList.textContent=error.message;}});
$("open-settings").addEventListener("click", () => { operationsSection.hidden = !state.identity.admin; auditList.replaceChildren(); moreAudit.hidden = true; operationDetails.textContent = "诊断在当前浏览器下载，包含会话摘要和原始错误。不会自动上传。"; });
exportDiagnostics.addEventListener("click", async () => {
  exportDiagnostics.disabled = true;
  try {
    const diagnostic = await api("/v1/diagnostics"), url = URL.createObjectURL(new Blob([JSON.stringify(diagnostic, null, 2)], { type: "application/json" }));
    const link = make("a"); link.href = url; link.download = `rove-diagnostics-${Date.now()}.json`; link.click(); setTimeout(() => URL.revokeObjectURL(url), 1000);
    operationDetails.textContent = `诊断已生成。数据库 schema ${diagnostic.storage.schema}，附件占用 ${(diagnostic.storage.files.reserved_bytes / 1024 / 1024).toFixed(1)} MiB。通知投递：${diagnostic.notification_channel.configured ? "已配置渠道，provider接受记录见诊断" : "未配置后台渠道"}。`;
  } catch (error) { operationDetails.textContent = error.message; } finally { exportDiagnostics.disabled = false; }
});
async function loadAudit(append = false) {
  try {
    const page = await api(`/v1/audit${append && auditCursor ? `?before=${auditCursor}` : ""}`); auditCursor = page.next_cursor; moreAudit.hidden = !auditCursor;
    if (!append) auditList.replaceChildren();
    for (const event of page.items) { const row = make("div", "management-card"); row.append(make("strong", "", `${event.method} · ${event.status === 102 ? "结果未确认" : event.status}`), make("p", "muted-copy", `${event.target}\n${event.actor} · ${new Date(event.created_at_ms).toLocaleString()}${event.command_id ? ` · ${event.command_id}` : ""}`)); auditList.append(row); }
    while (auditList.children.length > 128) auditList.firstChild.remove();
    operationDetails.textContent = page.items.length ? "已载入操作记录。102表示服务中断等原因下结果尚未确认。" : "还没有操作记录。";
  } catch (error) { operationDetails.textContent = error.message; }
}
showAudit.addEventListener("click", () => loadAudit()); moreAudit.addEventListener("click", () => loadAudit(true));
