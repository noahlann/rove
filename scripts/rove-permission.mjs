#!/usr/bin/env node
import http from "node:http";

// Opt-in, synchronous. Do not use as an observation hook.
const provider = process.argv[2];
const socketPath = process.env.ROVE_HOOK_SOCKET;
const event = { claude: "PermissionRequest", gemini: "BeforeTool" }[provider];
let finished = false;
function finish(allow) {
  if (finished) return;
  finished = true;
  const output = provider === "claude"
    ? { hookSpecificOutput: { hookEventName: event, decision: allow
        ? { behavior: "allow" } : { behavior: "deny", message: "Rove: denied or unavailable" } } }
    : allow ? { decision: "allow" } : { decision: "deny", reason: "Rove: denied or unavailable" };
  process.stdout.write(JSON.stringify(output) + "\n", () => process.exit(0));
}
const timer = setTimeout(() => finish(false), 95000);
timer.unref();
try {
  if (!socketPath || !["claude", "gemini"].includes(provider)) throw new Error();
  let length = 0;
  const chunks = [];
  for await (const chunk of process.stdin) {
    length += chunk.length;
    if (length > 16384) throw new Error();
    chunks.push(chunk);
  }
  const { hook_event_name, session_id, tool_name, cwd, tool_input } = JSON.parse(Buffer.concat(chunks));
  if (hook_event_name !== event) throw new Error();
  const payload = JSON.stringify({ provider, session_id, tool_name, cwd, tool_input });
  const request = http.request({
    socketPath, path: "/v1/permissions", method: "POST", headers: { "Content-Type": "application/json" }
  }, response => {
    let body = "";
    response.on("error", () => finish(false));
    response.on("data", chunk => { body += chunk; if (body.length > 512) finish(false); });
    response.on("end", () => {
      try { finish(response.statusCode === 200 && JSON.parse(body).allow === true); }
      catch { finish(false); }
    });
  });
  request.on("error", () => finish(false));
  request.end(payload);
} catch { finish(false); }
