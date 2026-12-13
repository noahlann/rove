#!/usr/bin/env node
import http from "node:http";
import { randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";

// Grok may also import hooks from Claude's settings. Only report its own event.
function fromGrok(native) {
  if (typeof native.transcript_path === "string" && native.transcript_path.includes("/.grok/")) return true;
  let pid=process.ppid;
  for(let depth=0;depth<5 && pid>1;depth++){
    try {
      const info=readFileSync('/proc/'+pid+'/status','utf8');
      const name=info.match(/^Name:\s+(\S+)/m)?.[1];
      if(name==='grok'||name?.startsWith('grok-'))return true;
      if(name==='claude')return false;
      pid=Number(info.match(/^PPid:\s+(\d+)/m)?.[1]);
    } catch {break;}
  }
  return false;
}

// A failed observation must never block or decide a native permission request.
const timer = setTimeout(() => process.exit(0), 200);
timer.unref();
try {
  const socketPath = process.env.ROVE_HOOK_SOCKET || process.argv[4];
  if (!socketPath) process.exit(0);
  let size = 0; const chunks = [];
  for await (const chunk of process.stdin) { size += chunk.length; if (size > 16384) process.exit(0); chunks.push(chunk); }
  const native = JSON.parse(Buffer.concat(chunks).toString("utf8"));
  const provider = process.argv[2] || "claude";
  if(provider==='claude' && process.argv[5]==='--minimal' && fromGrok(native))process.exit(0);
  const events = { SessionStart: "session_start", PermissionRequest: "permission_requested", Notification: "notification", Stop: "turn_stopped", StopFailure: "failed", SessionEnd: "session_end", ...(provider==="gemini"?{AfterAgent:"turn_stopped"}:{}) };
  const kind = events[native.hook_event_name || process.argv[3]];
  if (!kind || !native.session_id) process.exit(0);
  const context = {};
  for (const key of ["cwd", "message", "notification_type", "stop_reason", "error"]) if (typeof native[key] === "string") context[key] = native[key];
  const launch = process.env.ROVE_HOOK_LAUNCH || "";
  const hint = /^[a-z0-9_-]{1,128}$/i.test(launch) ? "rove-launch:" + launch : native.runtime_hint || "";
  const payload = JSON.stringify({ schema_version: 1, provider, native_session_id: native.session_id, runtime_hint: hint, native_event_id: native.event_id || randomUUID(), kind, occurred_at_ms: Date.now(), context: process.argv[5] === '--minimal' ? {} : context });
  if (Buffer.byteLength(payload) > 16384) process.exit(0);
  const request = http.request({ socketPath, path: "/v1/hooks", method: "POST", timeout: 150, headers: { "Content-Type": "application/json", "Content-Length": Buffer.byteLength(payload) } }, response => { response.resume(); response.on("end", () => process.exit(0)); });
  request.on("timeout", () => request.destroy()); request.on("error", () => process.exit(0)); request.end(payload);
} catch { process.exit(0); }
