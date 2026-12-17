import {existsSync, readFileSync, statSync} from 'node:fs';
import {homedir} from 'node:os';
import {join, isAbsolute} from 'node:path';
import {parseEnv} from 'node:util';
import {createServer, request} from 'node:http';
import {once} from 'node:events';

export const configPath = join(homedir(), '.config/rove/desktop.env');
export const dataDir = join(homedir(), '.local/share/rove/desktop');
const socket = join(process.env.XDG_RUNTIME_DIR || '/run/user/' + process.getuid(), 'rove-desktop/control.sock');

export function pairingOrigin(value) {
  if (!value) return;
  const url = URL.parse(value);
  if (!url || url.protocol !== 'https:' || url.username || url.password ||
      url.pathname !== '/' || url.search || url.hash || url.origin.length > 256 ||
      !/^https:\/\/[a-zA-Z0-9.:\[\]-]+\/?$/.test(value))
    throw Error('ROVE_PUBLIC_ORIGIN must be an HTTPS origin without credentials or a path.');
  return url.origin;
}

export function settings(source = readFileSync(configPath, 'utf8')) {
  const env = parseEnv(source);
  const workspace = env.ROVE_WORKSPACE_ROOT || join(dataDir, 'workspace');
  const mode = env.ROVE_CODEX_MODE || 'shared';
  const codexHome = env.CODEX_HOME || join(homedir(), '.codex');
  if (!['shared', 'auto', 'managed'].includes(mode)) throw Error('Invalid ROVE_CODEX_MODE');
  if (!isAbsolute(codexHome) || !isAbsolute(workspace)) throw Error('Use absolute paths in ' + configPath);
  return {workspace, mode, codexHome, origin:pairingOrigin(env.ROVE_PUBLIC_ORIGIN),
    name:env.ROVE_MACHINE_NAME, audio:env.ROVE_CODEX_AUDIO || '0',
    control:join(codexHome, 'app-server-control/app-server-control.sock')};
}

export function sharedReady(config) {
  return config.mode !== 'shared' || statSync(config.control, {throwIfNoEntry:false})?.isSocket() === true;
}

export function showQR(rows) {
  const light = '0'.repeat(rows.length + 8);
  const bits = [light,light,light,light,...rows.map(line=>'0000'+line+'0000'),light,light,light,light,light];
  for (let i=0; i<bits.length; i+=2) {
    const line = [...bits[i]].map((v,j)=>' ▄▀█'[Number(v)*2+Number(bits[i+1][j])]).join('');
    console.log('\x1b[30;107m'+line+'\x1b[0m');
  }
}

// Only the systemd user can enter RuntimeDirectory. Never persist the admin token.
export async function serveDesktop(base, headers, origin, release) {
  const dir = statSync(join(socket, '..'));
  if (dir.uid !== process.getuid() || (dir.mode & 0o077) || existsSync(socket))
    throw Error('Expected an empty private Rove runtime directory');
  const server = createServer({requestTimeout:5000, headersTimeout:5000}, async (req,res) => {
    res.setHeader('Connection','close');
    const scope = req.method === 'POST' && /^\/pair\/(read|control)$/.exec(req.url)?.[1];
    const status = req.method === 'GET' && req.url === '/status';
    if (!status && !scope) return res.writeHead(404).end();
    if (!base) return res.end(JSON.stringify(status
      ? {release,waiting:true} : {error:'Waiting for shared Codex.'}));
    if (scope && !origin) return res.end(JSON.stringify({error:'Set ROVE_PUBLIC_ORIGIN in '+configPath+' and restart Rove.'}));
    try {
      const url = status ? '/v1/workbench' : '/v1/pairing/tickets';
      const r = await fetch(base+url, {headers, redirect:'error', signal:AbortSignal.timeout(5000),
        method:req.method, body:scope ? JSON.stringify({scope, endpoint:origin}) : undefined});
      if (!r.ok) return res.end(JSON.stringify({error:'Rove HTTP '+r.status}));
      const v = await r.json();
      res.end(JSON.stringify(status ? {
        release,connected:v.connected, mode:v.mode, version:v.version, history:v.capabilities.history,
        busy:v.tasks.some(t=>t.pending_count!==0 || !['idle','archived','offline','interrupted','failed'].includes(t.status)),
        current:v.tasks.filter(t=>!['offline','archived'].includes(t.status)).length,
      } : {origin, rows:v.qr_rows, expires:v.expires_at_ms}));
    } catch {
      res.end(JSON.stringify({error:'Rove request failed. Check rove logs.'}));
    }
  });
  server.maxConnections = 4;
  server.setTimeout(7000, client=>client.destroy());
  server.listen(socket);
  await once(server, 'listening');
  return server;
}

export async function desktopRequest(scope) {
  const req = request({socketPath:socket, path:scope ? '/pair/'+scope : '/status',
    method:scope ? 'POST' : 'GET', signal:AbortSignal.timeout(7000)});
  req.end();
  const [res] = await once(req, 'response');
  let body = '';
  for await (const chunk of res) {
    body += chunk;
    if (body.length > 65536) throw Error('Oversized Rove response');
  }
  const result = JSON.parse(body);
  if (result.error) throw Error(result.error);
  return result;
}
