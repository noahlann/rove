"use strict";

const imageJobs = new Map();
let imageActive = 0, goalAttempt = null, scrollIntent = 0, lastScrollIntent = -1000;
for (const event of ["wheel", "touchstart", "touchmove", "pointerdown", "keydown", "pointermove"]) $("conversation").addEventListener(event, event => { if (event.type === "pointermove" && !event.buttons) return; scrollIntent++; lastScrollIntent = performance.now(); }, { passive: true });
$("conversation").addEventListener("scroll", () => { const near = $("conversation").scrollHeight - $("conversation").scrollTop - $("conversation").clientHeight < 100; if (performance.now() - lastScrollIntent < 1000) state.autoFollow = near; $("jump-latest").hidden = near; }, { passive: true });
$("jump-latest").addEventListener("click", () => { state.autoFollow = true; $("conversation").scrollTop = $("conversation").scrollHeight; });
const imageObserver = new IntersectionObserver(entries => {
  for (const entry of entries) if (entry.isIntersecting) { const job = imageJobs.get(entry.target); if (job) job.visible = true; }
  pumpImages();
}, { rootMargin: "200px" });

function releaseMedia(root) {
  for (const [node, job] of imageJobs) if (job.mounted && !node.isConnected || root?.contains(node)) {
    imageObserver.unobserve(node); job.controller?.abort(); if (job.url) URL.revokeObjectURL(job.url); imageJobs.delete(node);
  }
}

function imageNode(source, taskId = state.selected, alt = "图片") {
  releaseMedia();
  const figure = make("figure", "chat-image"), caption = make("figcaption", "", alt);
  figure.append(caption);
  if (/^https?:/i.test(source)) {
    const link = make("a", "", "打开外部图片"); link.href = source; link.target = "_blank"; link.rel = "noopener noreferrer"; figure.append(link); return figure;
  }
  if (imageJobs.size >= 128 || !taskId || !source || source.length > 2048) { caption.textContent = "图片超出当前显示范围"; return figure; }
  const image = make("img"); image.alt = alt; image.decoding = "async"; image.hidden = true;
  const retry = make("button", "text-button", "加载图片"); retry.type = "button";
  const job = { source, taskId, image, caption, retry, visible: false, started: false, url: null, controller: null };
  retry.addEventListener("click", () => { job.started = false; job.visible = true; pumpImages(); });
  image.addEventListener("click", () => {
    const dialog = make("dialog", "image-lightbox"), full = make("img"), close = make("button", "secondary-button", "关闭图片");
    full.src = image.src; full.alt = image.alt; close.type = "button"; close.addEventListener("click", () => dialog.close());
    dialog.append(close, full); dialog.addEventListener("close", () => dialog.remove(), { once: true }); document.body.append(dialog); dialog.showModal();
  });
  figure.append(image, retry); imageJobs.set(figure, job); imageObserver.observe(figure); queueMicrotask(pumpImages); return figure;
}

function pumpImages() {
  releaseMedia();
  for (const [node, job] of imageJobs) {
    if (node.isConnected) job.mounted = true;
    if (imageActive >= 4) break;
    if (!job.visible || job.started || !node.isConnected) continue;
    job.started = true; imageActive++; job.retry.hidden = true; job.caption.textContent = "正在加载图片…";
    job.controller = new AbortController();
    const endpoint = job.source.startsWith("artifact:") ? `/v1/files/${encodeURIComponent(job.source.slice(9))}/content` : `/v1/tasks/${encodeURIComponent(job.taskId)}/media?${new URLSearchParams({ path: job.source })}`;
    fetch(endpoint, { headers: { Authorization: `Bearer ${state.token}` }, credentials: "omit", cache: "no-store", signal: job.controller.signal }).then(async response => {
      if (!response.ok) throw new Error((await response.json()).message || "图片读取失败");
      const length = Number(response.headers.get("Content-Length"));
      if (!length || length > 10485760) { await response.body?.cancel(); throw new Error("图片大小无效或超过10 MiB"); }
      const blob = await response.blob(); if (blob.size > 10485760) throw new Error("图片超过10 MiB");
      if (!imageJobs.has(node) || !node.isConnected) return;
      if (job.url) URL.revokeObjectURL(job.url);
      const container = $("conversation"), follow = state.autoFollow, intent = scrollIntent;
      job.image.onload = () => { if (follow && intent === scrollIntent && job.taskId === state.selected) container.scrollTop = container.scrollHeight; };
      job.url = URL.createObjectURL(blob); job.image.src = job.url; job.image.hidden = false; job.caption.textContent = job.image.alt;
      job.image.onerror = () => { job.caption.textContent = "图片无法解码"; job.retry.hidden = false; };
    }).catch(error => { if (error.name !== "AbortError" && node.isConnected) { job.caption.textContent = error.message; job.retry.hidden = false; } })
      .finally(() => { imageActive--; pumpImages(); });
  }
}

function highlightCode(node, text, language) {
  const aliases = { sh: "bash", shell: "bash", shellscript: "bash", js: "javascript", ts: "typescript", rs: "rust", py: "python" };
  const lang = aliases[language] || language;
  node.className = "hljs";
  if (lang && hljs.getLanguage(lang)) node.innerHTML = hljs.highlight(text, { language: lang, ignoreIllegals: true }).value;
  else node.textContent = text;
}

function diffNode(text) {
  const pre = make("pre", "code-diff");
  let oldLine = null, newLine = null;
  for (const line of text.split("\n")) {
    const hunk = line.match(/^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@/);
    if (hunk) { oldLine = Number(hunk[1]); newLine = Number(hunk[2]); }
    const meta = line.startsWith("+++") || line.startsWith("---") || line.startsWith("@@") || line.startsWith("diff ") || line.startsWith("index ");
    const row = make("span", meta ? "diff-meta" : line.startsWith("+") ? "diff-add" : line.startsWith("-") ? "diff-del" : "diff-context");
    const old = !meta && oldLine !== null && !line.startsWith("+") && !line.startsWith("\\") ? oldLine++ : "";
    const next = !meta && newLine !== null && !line.startsWith("-") && !line.startsWith("\\") ? newLine++ : "";
    const gutter = make("b", "diff-gutter", `${String(old).padStart(4)} ${String(next).padStart(4)} `); gutter.setAttribute("aria-hidden", "true");
    row.append(gutter, document.createTextNode(line || " ")); pre.append(row);
  }
  return pre;
}

function copyButton(text) {
  const button = make("button", "text-button code-copy", "复制"); button.type = "button";
  button.addEventListener("click", async () => { try { await navigator.clipboard.writeText(text); button.textContent = "已复制"; } catch { button.textContent = "复制失败，请选择文本复制"; } }); return button;
}

function renderMarkdown(parent, text, taskId = state.selected) {
  releaseMedia(parent);
  const sources = [], renderer = new marked.Renderer();
  renderer.html = token => token.raw.replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;");
  renderer.image = token => { const index = sources.push({ source: token.href, alt: token.text }) - 1; return `<span data-rove-image="${index}"></span>`; };
  const fragment = DOMPurify.sanitize(marked.parse(text, { renderer, gfm: true, breaks: false, async: false }), {
    RETURN_DOM_FRAGMENT: true, USE_PROFILES: { html: true }, FORBID_TAGS: ["img", "form", "style", "video", "audio"], FORBID_ATTR: ["style", "id", "name"],
  });
  for (const placeholder of fragment.querySelectorAll("[data-rove-image]")) {
    const source = sources[Number(placeholder.dataset.roveImage)]; if (source) placeholder.replaceWith(imageNode(source.source, taskId, source.alt)); else placeholder.remove();
  }
  for (const link of fragment.querySelectorAll("a")) {
    const href = link.getAttribute("href") || "";
    if (/^(https?:|mailto:|#)/i.test(href)) { link.target = "_blank"; link.rel = "noopener noreferrer"; }
    else { link.removeAttribute("href"); link.title = href; link.append(copyButton(href)); }
  }
  for (const code of fragment.querySelectorAll("pre > code")) {
    const language = [...code.classList].find(name => name.startsWith("language-"))?.slice(9), source = code.textContent;
    if (language === "diff" || language === "patch") code.parentElement.replaceWith(diffNode(source), copyButton(source));
    else { highlightCode(code, source, language); code.parentElement.after(copyButton(source)); }
  }
  for (const input of fragment.querySelectorAll("input")) { input.disabled = true; input.type = "checkbox"; }
  parent.replaceChildren(fragment);
}

function renderRichItem(node, item, taskId = state.selected) {
  releaseMedia(node.body); node.body.replaceChildren();
  if (item.changes?.length) {
    for (const change of item.changes) { const file = make("section", "file-diff"); file.append(make("h4", "", `${change.kind} · ${change.path}${change.move_path ? ` → ${change.move_path}` : ""}`), diffNode(change.diff), copyButton(change.diff)); node.body.append(file); }
  } else if (item.content?.length) {
    for (const part of item.content) { if (part.type === "image") node.body.append(imageNode(part.source, taskId)); else { const paragraph = make("p", "", part.text); node.body.append(paragraph); } }
  } else if (["assistant", "plan"].includes(item.kind) && item.status === "completed") renderMarkdown(node.body, item.text, taskId);
  else node.body.textContent = item.text || (node.tool ? "等待工具输出…" : "");
}

function conversationControls() {
  const task = state.task, live = task && !["offline", "archived"].includes(task.status);
  $("collaboration-mode").disabled = !state.capabilities.plan_mode || !state.identity.control || state.sending || ["running", "starting"].includes(task?.status) || state.archiveView;
  $("native-mode").textContent = task?.collaboration_mode === "plan" ? "当前：Plan" : task?.collaboration_mode === "default" ? "当前：执行" : "";
  $("open-goal").disabled = !live || !state.capabilities.goals || !state.identity.control || state.sending || !state.connected;
  const goal = task?.goal; $("goal-state").hidden = !goal;
  if (goal) { const labels = { active: "执行中", paused: "已暂停", blocked: "受阻", usageLimited: "用量受限", budgetLimited: "预算已用完", complete: "已完成" }; $("goal-state").textContent = `${labels[goal.status] || goal.status} · ${goal.objective} · ${goal.tokensUsed} tokens${goal.tokenBudget ? ` / ${goal.tokenBudget}` : ""} · ${goal.timeUsedSeconds}s`; }
}

$("open-goal").addEventListener("click", () => {
  const goal = state.task?.goal; $("goal-objective").value = goal?.objective || ""; $("goal-budget").value = goal?.tokenBudget || ""; $("goal-operation").textContent = "";
  for (const id of ["goal-pause", "goal-complete", "goal-clear"]) $(id).disabled = !goal;
  $("goal-dialog").dataset.task = state.selected; $("goal-dialog").showModal();
});
async function changeGoal(kind, goal) {
  const task = state.task; if (!task || $("goal-dialog").dataset.task !== task.id || state.sending) return;
  const payload = { runtime_epoch: task.runtime_epoch, history_generation: task.history_generation || "", ...(goal ? { goal } : {}) }, key = JSON.stringify([task.id, kind, payload]);
  if (goalAttempt?.key !== key) goalAttempt = { key, path: `/v1/tasks/${encodeURIComponent(task.id)}/manage/${kind}`, body: { command_id: uuid(), ...payload } };
  state.sending = true; controls(); $("goal-operation").textContent = "正在提交原生目标操作…";
  for (const button of $("goal-form").querySelectorAll("button")) button.disabled = true;
  try { await api(goalAttempt.path, goalAttempt.body); goalAttempt = null; $("goal-operation").textContent = "Codex 已接收目标操作。"; }
  catch (error) { $("goal-operation").textContent = error.message; if (error.rejected) goalAttempt = null; }
  finally { state.sending = false; for (const button of $("goal-form").querySelectorAll("button")) button.disabled = false; controls(); }
}
$("goal-form").addEventListener("submit", event => { event.preventDefault(); changeGoal("goal-set", { objective: $("goal-objective").value, status: "active", token_budget: $("goal-budget").value ? Number($("goal-budget").value) : null }); });
$("goal-pause").addEventListener("click", () => changeGoal("goal-set", { objective: null, status: "paused", token_budget: null }));
$("goal-complete").addEventListener("click", () => changeGoal("goal-set", { objective: null, status: "complete", token_budget: null }));
$("goal-clear").addEventListener("click", () => changeGoal("goal-clear"));
$("goal-close").addEventListener("click", () => $("goal-dialog").close());
