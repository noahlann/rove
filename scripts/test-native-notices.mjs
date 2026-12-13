import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { once } from "node:events";
import { mkdtemp, rm } from "node:fs/promises";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";

const dir = await mkdtemp(join(tmpdir(), "rove-notices-"));
const server = createServer().listen(0, "127.0.0.1");
await once(server, "listening");
const addr = "127.0.0.1:" + server.address().port;
server.close();
await once(server,"close");
const admin = randomUUID();
const daemon = spawn(process.argv[2] || "target/debug/rove-daemon", [], {
  env: { PATH: process.env.PATH, ROVE_LISTEN: addr, ROVE_DATABASE: join(dir, "test.db"), ROVE_TOKEN: admin },
  stdio: ["ignore", "pipe", "inherit"]
});
const children = new Set();
async function api(path, body, token = admin, status = 200) {
  const r = await fetch("http://" + addr + "/v1/" + path, {
    headers: { Authorization: "Bearer " + token, "Content-Type": "application/json" },
    method: body ? "POST" : "GET", body: JSON.stringify(body), signal: AbortSignal.timeout(2500)
  });
  const v = await r.json();
  assert.equal(r.status, status, path + ": " + v.message);
  return v;
}
async function pair(scope) {
  const { ticket } = await api("pairing/tickets", { scope });
  const { token } = await api("pairing/exchange", { ticket, name: scope });
  return token;
}
function hook(script, provider, event, minimal = false) {
  const options = minimal ? [event, join(dir, 'hook.sock'), '--minimal'] : [];
  const p = spawn(process.execPath, ["scripts/rove-" + script + ".mjs", provider, ...options], {
    env: { ROVE_HOOK_SOCKET: join(dir, "hook.sock") }, stdio: ["pipe","pipe","inherit"]
  });
  children.add(p);
  let stdout = "";
  p.stdout.on("data", b => stdout += b);
  p.stdin.end(JSON.stringify({ session_id: "fixture", hook_event_name: event, event_id: event, cwd: dir,
    ...(minimal ? {transcript_path: join(dir,'.grok','fixture.jsonl'),message:'do not forward'} : {}),
    tool_name: "Read", tool_input: { file_path: "example" } }));
  return once(p, "close").then(([code]) => {
    children.delete(p);
    assert.equal(code, 0);
    return stdout && JSON.parse(stdout);
  });
}
try {
  await once(daemon.stdout, "data", {signal: AbortSignal.timeout(5000)});
  const read = await pair("read"), control = await pair("control");
  await api("identity", undefined, read);
  assert.equal((await api("push/device", undefined, read)).configured,false);
  await api("push/device",{enabled:true,token:"test-token-placeholder"},read,503);
  await api("push/device",{enabled:false},admin,403);
  await hook("hook","claude","Notification");
  await hook("hook","claude","Notification");
  const notices = (await api("notifications")).items;
  assert.equal(notices.length,1);
  assert.equal(notices[0].kind,"hook_notification");
  await hook("hook","claude","Stop",true);
  assert.equal((await api("notifications")).items.length,1);
  await hook("hook","grok","Stop",true);
  const records=(await api("observations")).items;
  assert.equal(records.filter(r=>r.provider==="grok").length,1);
  assert.deepEqual(records.find(r=>r.provider==="grok").context,{});
  assert.equal(records.find(r=>r.provider==="claude").kind,"notification");
  const grok=(await api("notifications")).items.find(n=>n.kind==="hook_turn_stopped");
  assert.ok(grok);
  const observation=await api("notifications/"+encodeURIComponent(grok.id));
  assert.equal(observation.observation.provider,"grok");
  assert.equal(observation.status,"stopped");
  await api("notifications/clear",{scope:"one",id:grok.id},read,403);
  assert.equal((await api("notifications/clear",{scope:"one",id:grok.id},control)).count,1);
  await api("notifications/"+encodeURIComponent(grok.id),undefined,read,404);
  for (const [provider,event,allow] of [["claude","PermissionRequest",true],["gemini","BeforeTool",false]]) {
    const response = hook("permission",provider,event);
    let item;
    for (let i=0; i<60 && !item; i++) {
      await sleep(25);
      item = (await api("notifications")).items.find(n=>n.kind==="native_permission" && n.status==="open");
    }
    assert.ok(item);
    const key = encodeURIComponent(item.id), path = "permissions/" + key;
    assert.equal((await api("notifications/"+key)).kind,"native_permission");
    await api("notifications/clear",{scope:"all",through_ms:Date.now()},control);
    assert.equal((await api("notifications/"+key)).status,"open");
    assert.equal((await api(path)).provider,provider);
    const decision = {command_id: randomUUID(), allow};
    await api(path,decision,read,403);
    const receipt = await api(path,decision,control);
    assert.equal(receipt.native_confirmed,false);
    assert.deepEqual(await api(path,decision,control),receipt);
    await api(path,{...decision,allow:!allow},control,409);
    await api(path,{...decision,command_id:randomUUID()},admin,409);
    await api(path,undefined,read,409);
    const reply=await response;
    if (provider==="claude") assert.equal(reply.hookSpecificOutput.decision.behavior,"allow");
    else assert.equal(reply.decision,"deny");
  }
  console.log("PASS: Grok import deduplication, minimal context, push configuration guard, read/control, Claude allow, Gemini deny, duplicate and closed requests");
} finally {
  for (const child of children) child.kill();
  if (daemon.exitCode===null && !daemon.signalCode) {
    const exited=once(daemon,"exit");
    daemon.kill("SIGTERM");
    const timer=setTimeout(()=>daemon.kill("SIGKILL"),3000);
    await exited;
    clearTimeout(timer);
  }
  await rm(dir,{recursive:true,force:true});
}
